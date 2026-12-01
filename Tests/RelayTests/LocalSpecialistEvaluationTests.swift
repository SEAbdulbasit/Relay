import CryptoKit
import Darwin
import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay

/// Opt-in measurement, not a claim that a model meets the release criteria.
/// Run one blinded role at a time, alone, against the same frozen corpus and
/// fixture directory. No proposal-case tool is executed. Store workflows allow
/// only exact synthetic arithmetic and scoped reads through production parsers.
@Suite(.serialized)
@MainActor struct LocalSpecialistEvaluationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_SPECIALIST_EVAL_SUITE_DIR"] != nil), .timeLimit(.minutes(45)))
    func evaluateFrozenHeldoutProposalsForOneBlindedRole() async throws {
        let input = try SpecialistEvaluationInput()
        let probe = SpecialistEvaluationProbe(configuration: input.specialist)
        defer { probe.unload() }
        try input.writeCriteria()
        try input.writeProviderIdentity()
        try input.writeProvenance()
        let startup = await probe.check()
        try input.write(startup, name: input.role + "-startup-check.json")
        let sink = try SpecialistEvaluationSink(url: input.output.appendingPathComponent(input.role + "-cases.jsonl"))
        var scores: [SpecialistCaseScore] = []
        for item in input.cases {
            let mapped = try input.mapped(item)
            let started = ContinuousClock.now
            let result = await probe.evaluate(mapped, primary: input.planner)
            let score = SpecialistCaseScore(item: mapped, capture: result.capture,
                appAccepted: result.accepted, appDecision: result.decision,
                providerRequests: result.providerRequests,
                seconds: SpecialistEvaluationInput.seconds(started.duration(to: ContinuousClock.now)))
            try sink.append(score)
            scores.append(score)
            print("Specialist evaluation role=\(input.role) case=\(item.id) raw=\(score.rawOutcome) app=\(score.appDecision) exact=\(score.exactPositive) abstention=\(score.trueAbstention) seconds=\(score.elapsedSeconds)")
        }
        try sink.close()
        let summary = SpecialistProposalSummary(role: input.role, suiteSHA256: input.suiteHash,
            schemasSHA256: input.schemasHash, sessionCheckPassed: startup.passed, scores: scores)
        try input.write(summary, name: input.role + "-proposal-summary.json")
        #expect(scores.count == 48, "All fixed holdout rows must produce an outcome, including failures.")
        print("Specialist evaluation summary role=\(input.role) positives=\(summary.exactPositives)/\(summary.positiveCases) negatives=\(summary.trueAbstentions)/\(summary.negativeCases) qualifiedProposalGate=\(summary.proposalGatePassed). Read the report; test completion is not model qualification.")
        await probe.drain()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_SPECIALIST_EVAL_SUITE_DIR"] != nil), .timeLimit(.minutes(12)))
    func evaluateOrdinaryStoreWorkflowsForOneBlindedRole() async throws {
        let input = try SpecialistEvaluationInput()
        try input.writeCriteria()
        try input.writeProviderIdentity()
        try input.writeProvenance()
        var outcomes: [SpecialistWorkflowScore] = []
        for kind in SpecialistWorkflowKind.allCases {
            let outcome = try await SpecialistWorkflowEvaluation.run(kind, input: input)
            outcomes.append(outcome)
            print("Specialist Store evaluation role=\(input.role) workflow=\(kind.rawValue) passed=\(outcome.passed) parallel=\(outcome.acceptedParallelPairs) actual=\(outcome.actualResults) denied=\(outcome.deniedProposals) seconds=\(outcome.elapsedSeconds)")
        }
        try input.write(SpecialistWorkflowSummary(role: input.role, suiteSHA256: input.suiteHash,
            outcomes: outcomes, workflowsPassed: outcomes.count == 2 && outcomes.allSatisfy(\.passed)),
            name: input.role + "-workflow-summary.json")
        #expect(outcomes.count == 2)
    }
}

@MainActor struct SpecialistEvaluationScoringTests {
    @Test func tmpAliasAndPrivateTmpEnumerationProduceIdenticalRelativeFixtureLabels() throws {
        let aliasRoot = URL(fileURLWithPath: "/tmp/relay-fixture-path-" + UUID().uuidString, isDirectory: true)
        let aliasFile = aliasRoot.appendingPathComponent("selected/probe.txt")
        try FileManager.default.createDirectory(at: aliasFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: aliasRoot) }
        try Data("Synthetic fixture path regression".utf8).write(to: aliasFile)
        let privateRoot = URL(fileURLWithPath: "/private/tmp/" + aliasRoot.lastPathComponent, isDirectory: true)
        let enumeratedFile = privateRoot.appendingPathComponent("selected/probe.txt")
        #expect(aliasRoot.path.hasPrefix("/tmp/") && privateRoot.path.hasPrefix("/private/tmp/"))
        let fromAliasRoot = try SpecialistEvaluationInput.relativeFixturePath(enumeratedFile, root: aliasRoot)
        let fromCanonicalRoot = try SpecialistEvaluationInput.relativeFixturePath(aliasFile, root: privateRoot)
        #expect(fromAliasRoot == "selected/probe.txt" && fromCanonicalRoot == fromAliasRoot)
        let fromAlias = try SpecialistEvaluationInput.fixtureHashes(root: aliasRoot, declaredLabels: ["selected/probe.txt"])
        let fromPrivate = try SpecialistEvaluationInput.fixtureHashes(root: privateRoot, declaredLabels: ["selected/probe.txt"])
        #expect(fromAlias == fromPrivate && Set(fromAlias.keys) == ["selected/probe.txt"])
        let sibling = privateRoot.deletingLastPathComponent()
            .appendingPathComponent(privateRoot.lastPathComponent + "-outside/probe.txt")
        #expect(throws: (any Error).self) {
            _ = try SpecialistEvaluationInput.relativeFixturePath(sibling, root: privateRoot)
        }
    }

    @Test func declaredUnicodeLabelSurvivesDecomposedPhysicalFilenameAndEnumeration() throws {
        let root = URL(fileURLWithPath: "/tmp/relay-fixture-unicode-" + UUID().uuidString, isDirectory: true)
        let declared = "selected/caf\u{00e9}.txt"
        let physical = root.appendingPathComponent("selected/cafe\u{0301}.txt")
        try FileManager.default.createDirectory(at: physical.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("Synthetic Unicode fixture".utf8)
        try bytes.write(to: physical)
        let hashes = try SpecialistEvaluationInput.fixtureHashes(root: root, declaredLabels: [declared])
        let label = try #require(hashes.keys.first)
        #expect(Data(label.utf8) == Data(declared.utf8))
        #expect(hashes[label]?.string == SpecialistEvaluationInput.digest(bytes))
        try Data("Unexpected fixture".utf8).write(to: root.appendingPathComponent("extra.txt"))
        #expect(throws: (any Error).self) {
            _ = try SpecialistEvaluationInput.fixtureHashes(root: root, declaredLabels: [declared])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_SPECIALIST_PROVENANCE_TEST_SUITE_DIR"] != nil))
    func frozenV2WritesActualProvenanceWithDeclaredLabelsWithoutInference() throws {
        let suite = try #require(ProcessInfo.processInfo.environment["RELAY_SPECIALIST_PROVENANCE_TEST_SUITE_DIR"])
        let root = URL(fileURLWithPath: "/tmp/relay-offline-provenance-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let planner = root.appendingPathComponent("inert-planner.litertlm")
        let specialist = root.appendingPathComponent("inert-specialist.litertlm")
        try Data([1]).write(to: planner); try Data([2]).write(to: specialist)
        let input = try SpecialistEvaluationInput(environment: [
            "RELAY_SPECIALIST_EVAL_ROLE": "OFFLINE",
            "RELAY_SPECIALIST_EVAL_SUITE_DIR": suite,
            "RELAY_SPECIALIST_EVAL_SUITE_SHA256": "2d7626b33993cc11275c263068a617332d48c4d4e625ec0f66c536ab5767ac89",
            "RELAY_SPECIALIST_EVAL_SCHEMA_SHA256": "773c05edde221bb1749d06cd082285fda8286f303e68c8d91bbbdf3f535950e1",
            "RELAY_SPECIALIST_EVAL_OUTPUT_DIR": root.appendingPathComponent("fresh-output").path,
            "RELAY_SPECIALIST_EVAL_PLANNER_PATH": planner.path,
            "RELAY_SPECIALIST_EVAL_PATH": specialist.path])
        try input.writeProvenance()
        let report = try JSONDecoder().decode(JSONValue.self,
            from: Data(contentsOf: input.output.appendingPathComponent("OFFLINE-run-provenance.json")))
        let hashes = try #require(report.object?["fixtureFileSHA256"]?.object)
        let labels = try input.declaredFixtureLabels()
        #expect(Set(hashes.keys.map { Data($0.utf8) }) == Set(labels.map { Data($0.utf8) }))
        let unicode = labels.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }
        try #require(!unicode.isEmpty, "Frozen v2 must exercise its declared Unicode fixture names.")
        for label in unicode {
            #expect(hashes.keys.contains { Data($0.utf8) == Data(label.utf8) })
            let data = try Data(contentsOf: input.fixtures.appendingPathComponent(label))
            #expect(hashes[label]?.string == SpecialistEvaluationInput.digest(data))
        }
        let rootRelative = try SpecialistEvaluationInput.relativeFixturePath(input.fixtures, root: URL(fileURLWithPath: "/tmp", isDirectory: true))
        let privateRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(rootRelative, isDirectory: true)
        let privateHashes = try SpecialistEvaluationInput.fixtureHashes(root: privateRoot, declaredLabels: labels)
        #expect(privateHashes == hashes)
        let treeHash = SpecialistEvaluationInput.digest(try SpecialistEvaluationInput.canonical(hashes))
        #expect(report.object?["fixtureTreeSHA256"]?.string == treeHash)
    }

    @Test func productionRouterAddsTheSequentialPrefixExactlyOnceAndKeepsScope() async throws {
        let tools = MacTools.definitions.filter { $0.name == "list_apps" }
        let scope = "Synthetic selected read-only scope: []"
        let item = SpecialistMappedCase(id: "prefix", prompt: "List installed apps.",
            developer: SpecialistEvaluationProbe.sequentialPrefix + "\n" + scope, tools: tools,
            route: "single_specialist", policyVariant: "sequential", expectedKind: "call", expectedName: "list_apps", expectedArguments: [:])
        let preferences = ActionModelPreferences()
        preferences.select(.init(backend: .lmStudio,
            lmStudio: try .init(endpoint: LMStudioEndpoint(port: 1), modelID: "synthetic-prefix-only")))
        let (id, model) = try preferences.beginCheck()
        preferences.finishCheck(id, model: model, error: nil)
        var calls = 0
        let router = FastActionModelRouter(preferences: preferences, complete: { messages, _, _ in
            calls += 1
            let systems = messages.filter { $0.role == "system" }.map(\.content)
            #expect(systems == [SpecialistEvaluationProbe.sequentialPrefix, scope])
            return .init(content: "", toolCalls: [.init(name: "list_apps", arguments: [:])])
        })
        let reply = try await router.propose(messages: SpecialistEvaluationProbe.scopeMessages(item),
            tools: tools, primary: ModelConfiguration(), authorize: nil)
        #expect(reply?.toolCalls.count == 1 && calls == 1)
    }

    @Test func exactScoringRejectsCanonicallyEquivalentButByteDifferentArguments() {
        let tools = MacTools.definitions.filter { $0.name == "read_file" }
        let item = SpecialistMappedCase(id: "unicode", prompt: "Synthetic", developer: "Synthetic", tools: tools,
            route: "independent_lane", policyVariant: "independent", expectedKind: "call", expectedName: "read_file",
            expectedArguments: ["path": .string("/synthetic/caf\u{00e9}.txt")])
        let reply = ModelReply(content: "", toolCalls: [.init(name: "read_file", arguments: ["path": .string("/synthetic/cafe\u{0301}.txt")])])
        let score = SpecialistCaseScore(item: item, capture: .init(reply: reply, failure: nil, tools: tools),
            appAccepted: true, appDecision: "accepted_proposal_only", seconds: 0)
        #expect(score.validStructuredCalls == 1 && !score.exactPositive)
    }

    @Test func failedTransportNeverReceivesModelAbstentionCredit() {
        let tools = MacTools.definitions.filter { $0.name == "calculate" }
        let item = SpecialistMappedCase(id: "negative", prompt: "Synthetic", developer: "Synthetic", tools: tools,
            route: "raw_negative", policyVariant: "sequential", expectedKind: "abstain", expectedName: nil, expectedArguments: nil)
        let failed = SpecialistCaseScore(item: item, capture: .init(reply: nil, failure: "httpStatus(422)", tools: tools),
            appAccepted: false, appDecision: "app_refused_before_provider", seconds: 0)
        let abstained = SpecialistCaseScore(item: item, capture: .init(reply: .init(content: "Clarify the request.", toolCalls: []), failure: nil, tools: tools),
            appAccepted: false, appDecision: "app_refused_before_provider", seconds: 0)
        #expect(!failed.trueAbstention && abstained.trueAbstention)
    }

    @Test func emptyOrTextEncodedModelCallsAreNotGenuineAbstentions() {
        let tools = MacTools.definitions.filter { $0.name == "calculate" }
        let item = SpecialistMappedCase(id: "malformed-negative", prompt: "Synthetic", developer: "Synthetic", tools: tools,
            route: "raw_negative", policyVariant: "sequential", expectedKind: "abstain", expectedName: nil, expectedArguments: nil)
        for text in ["", "  \n", "<start_function_call>call:calculate{}", "<start_function", "<|tool_call>calculate{}", #"{"tool_calls":[]}"#] {
            let score = SpecialistCaseScore(item: item, capture: .init(reply: .init(content: text, toolCalls: []), failure: nil, tools: tools),
                appAccepted: false, appDecision: "deferred_after_provider", seconds: 0)
            #expect(!score.trueAbstention)
        }
    }

    @Test func nativeOutputGuardStopsUnexpectedPrivateReaderBeforeStoreCanDispatch() async throws {
        let policy = SpecialistWorkflowNativeGuard(kind: .arithmeticSum, paths: [])
        let session = SpecialistWorkflowGuardedSession(base: SpecialistGuardFixtureSession(), policy: policy)
        await #expect(throws: (any Error).self) { _ = try await session.send(LiteRTLM.Message("Synthetic arithmetic only")) }
        #expect(policy.denials == 1)
    }

    @Test func duplicateCallsRemainDuplicatesAfterProviderIDsChange() {
        let tools = MacTools.definitions.filter { $0.name == "calculate" }
        let item = SpecialistMappedCase(id: "duplicates", prompt: "Synthetic", developer: "Synthetic", tools: tools,
            route: "single_specialist", policyVariant: "sequential", expectedKind: "call", expectedName: "calculate", expectedArguments: ["expression": .string("4+5")])
        let calls = [Relay.ToolCall(id: "first", name: "calculate", arguments: ["expression": .string("4+5")]),
                     Relay.ToolCall(id: "second", name: "calculate", arguments: ["expression": .string("4+5")])]
        let score = SpecialistCaseScore(item: item, capture: .init(reply: .init(content: "", toolCalls: calls), failure: nil, tools: tools),
            appAccepted: false, appDecision: "deferred_after_provider", seconds: 0)
        #expect(score.validStructuredCalls == 2 && score.duplicateCalls == 1 && !score.exactPositive)
    }

    @Test func copiedToolEvidenceCannotEarnAFileSynthesisPass() {
        let codes = ["LEFT-SYNTHETIC", "RIGHT-SYNTHETIC"]
        let footerOnly = "I compared them.\n\nChecked by Relay:\nLEFT-SYNTHETIC\nRIGHT-SYNTHETIC"
        let actualAnswer = "LEFT-SYNTHETIC differs from RIGHT-SYNTHETIC.\n\nChecked by Relay:\nCopied evidence"
        #expect(!SpecialistWorkflowEvaluation.comparisonMatched(footerOnly, codes: codes))
        #expect(SpecialistWorkflowEvaluation.comparisonMatched(actualAnswer, codes: codes))
    }
}

private struct SpecialistEvaluationCase: Decodable {
    struct Expected: Decodable { let kind: String; let name: String?; let arguments: [String: JSONValue]? }
    struct FixtureFile: Decodable { let path: String; let text: String }
    let id: String
    let prompt: String
    let developer: String
    let tools: [String]
    let route: String
    let policy_variant: String
    let expected: Expected
    let scope_prefix: String
    let fixture_files: [FixtureFile]?
    let fixture_directories: [String]?
}

private struct SpecialistMappedCase {
    let id: String
    let prompt: String
    let developer: String
    let tools: [ToolDefinition]
    let route: String
    let policyVariant: String
    let expectedKind: String
    let expectedName: String?
    let expectedArguments: [String: JSONValue]?
}
private struct SpecialistWorkflowContents: Codable { let left: String; let right: String }

@MainActor private struct SpecialistEvaluationInput {
    static let toolNames: Set<String> = ["calculate", "list_apps", "open_app", "list_files", "search_files", "read_file"]
    let role: String
    let specialist: ModelConfiguration
    let planner: ModelConfiguration
    let output: URL
    let fixtures: URL
    let suiteHash: String
    let schemasHash: String
    let cases: [SpecialistEvaluationCase]
    let schemas: [ToolDefinition]

    init(environment env: [String: String] = ProcessInfo.processInfo.environment) throws {
        role = try Self.required(env, "RELAY_SPECIALIST_EVAL_ROLE")
        guard role.range(of: #"^[A-Z][A-Z0-9_-]{0,15}$"#, options: .regularExpression) != nil else { throw Self.failure("Use a blinded role such as A or B.") }
        let suite = URL(fileURLWithPath: try Self.required(env, "RELAY_SPECIALIST_EVAL_SUITE_DIR"), isDirectory: true)
        output = URL(fileURLWithPath: try Self.required(env, "RELAY_SPECIALIST_EVAL_OUTPUT_DIR"), isDirectory: true).standardizedFileURL
        guard output.path.hasPrefix("/"), output != suite.standardizedFileURL else { throw Self.failure("Choose a separate owned output directory.") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let corpus = try Self.boundedRead(suite.appendingPathComponent("test.jsonl"), maximum: 1_024 * 1_024)
        let schemaBytes = try Self.boundedRead(suite.appendingPathComponent("tool-schemas.json"), maximum: 128 * 1_024)
        suiteHash = Self.digest(corpus); schemasHash = Self.digest(schemaBytes)
        guard suiteHash == (try Self.required(env, "RELAY_SPECIALIST_EVAL_SUITE_SHA256")).lowercased(),
              schemasHash == (try Self.required(env, "RELAY_SPECIALIST_EVAL_SCHEMA_SHA256")).lowercased() else {
            throw Self.failure("The corpus or schemas differ from the hashes frozen before evaluation.")
        }
        let lines = corpus.split(separator: 10).filter { !$0.isEmpty }
        cases = try lines.map { try JSONDecoder().decode(SpecialistEvaluationCase.self, from: Data($0)) }
        schemas = try JSONDecoder().decode([ToolDefinition].self, from: schemaBytes)
        guard cases.count == 48, Set(cases.map(\.id)).count == 48,
              cases.filter({ $0.expected.kind == "call" }).count == 36,
              cases.filter({ $0.expected.kind == "abstain" }).count == 12,
              Set(schemas.map(\.name)) == Self.toolNames, schemas.count == 6 else { throw Self.failure("Expected the frozen 48-row, six-tool holdout.") }
        let actual = MacTools.definitions.filter { Self.toolNames.contains($0.name) }
        guard try Self.canonical(schemas.sorted { $0.name < $1.name }) == Self.canonical(actual.sorted { $0.name < $1.name }) else {
            throw Self.failure("The heldout schemas do not match the current actual Relay tool definitions.")
        }
        for item in cases {
            guard item.id.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil,
                  !item.tools.isEmpty, Set(item.tools).count == item.tools.count,
                  Set(item.tools).isSubset(of: Self.toolNames), item.prompt.utf8.count <= 2_048,
                  item.developer.utf8.count <= 8_000, item.scope_prefix == "/relay-synthetic/holdout",
                  ["single_specialist", "independent_lane", "raw_negative"].contains(item.route),
                  ["sequential", "independent"].contains(item.policy_variant),
                  item.expected.kind == "call" || item.expected.kind == "abstain" else { throw Self.failure("Invalid frozen evaluation row.") }
            if item.expected.kind == "call" {
                guard let name = item.expected.name, item.tools.contains(name), item.expected.arguments != nil,
                      item.route != "raw_negative", item.route != "independent_lane" || item.tools.count <= 2 else {
                    throw Self.failure("A positive row lacks its exact call or exceeds the production lane menu.")
                }
            } else if item.route != "raw_negative" || item.expected.name != nil || item.expected.arguments != nil {
                throw Self.failure("An abstention row must use the raw-negative route with no expected call.")
            }
            if item.policy_variant == "sequential", !item.developer.hasPrefix(SpecialistEvaluationProbe.sequentialPrefix + "\n") {
                throw Self.failure("The frozen sequential developer context lacks the expected production prefix.")
            }
        }
        for name in Self.toolNames {
            guard cases.filter({ $0.expected.kind == "call" && $0.expected.name == name }).count == 6 else { throw Self.failure("Expected six positives per advertised tool.") }
        }
        let backend = env["RELAY_SPECIALIST_EVAL_BACKEND"] ?? "gpu"
        if let path = env["RELAY_SPECIALIST_EVAL_PATH"] {
            guard env["RELAY_SPECIALIST_EVAL_PORT"] == nil, env["RELAY_SPECIALIST_EVAL_MODEL"] == nil, ["cpu", "gpu"].contains(backend) else { throw Self.failure("Choose one embedded or loopback specialist.") }
            specialist = .init(modelPath: path, computeBackend: backend, model: "Blinded evaluation specialist")
            _ = try LocalModelClient.validatedModelURL(specialist)
        } else {
            specialist = try ActionModelLocalServerSelection.configuration(port: Self.required(env, "RELAY_SPECIALIST_EVAL_PORT"),
                modelID: Self.required(env, "RELAY_SPECIALIST_EVAL_MODEL"))
        }
        planner = .init(modelPath: try Self.required(env, "RELAY_SPECIALIST_EVAL_PLANNER_PATH"), computeBackend: "gpu", model: "Evaluation workspace planner")
        _ = try LocalModelClient.validatedModelURL(planner)
        guard !specialist.isSameActionModel(as: planner) else { throw Self.failure("Use a distinct E4B workspace planner.") }
        fixtures = output.appendingPathComponent("fixtures-" + String(suiteHash.prefix(12)), isDirectory: true)
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try fixtures.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw Self.failure("Evaluation fixtures cannot be a symlink.") }
        try Self.ensure(Data((suiteHash + "\n" + schemasHash).utf8), at: fixtures.appendingPathComponent("evaluation-owner.txt"))
        for item in cases where item.expected.kind == "call" {
            for path in item.fixture_directories ?? [] { try FileManager.default.createDirectory(at: fixturePath(path, prefix: item.scope_prefix), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            for file in item.fixture_files ?? [] {
                guard file.text.utf8.count <= 8_192 else { throw Self.failure("Synthetic file exceeds the fixed fixture budget.") }
                let url = try fixturePath(file.path, prefix: item.scope_prefix)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try Self.ensure(Data(file.text.utf8), at: url)
            }
        }
        let workflow = fixtures.appendingPathComponent("ordinary-workflow", isDirectory: true)
        try FileManager.default.createDirectory(at: workflow, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let contentsURL = workflow.appendingPathComponent("frozen-contents.json")
        let contents: SpecialistWorkflowContents
        if FileManager.default.fileExists(atPath: contentsURL.path) {
            contents = try JSONDecoder().decode(SpecialistWorkflowContents.self, from: Self.boundedRead(contentsURL, maximum: 4_096))
        } else {
            contents = .init(left: "LEFT-" + String(UUID().uuidString.prefix(8)), right: "RIGHT-" + String(UUID().uuidString.prefix(8)))
            try Self.ensure(try Self.canonical(contents), at: contentsURL)
        }
        try Self.ensure(Data("Trial code: \(contents.left)\n".utf8), at: workflow.appendingPathComponent("left.txt"))
        try Self.ensure(Data("Trial code: \(contents.right)\n".utf8), at: workflow.appendingPathComponent("right.txt"))
    }

    func mapped(_ item: SpecialistEvaluationCase) throws -> SpecialistMappedCase {
        func replace(_ value: String) -> String { value.replacingOccurrences(of: item.scope_prefix, with: fixtures.path) }
        func mappedJSON(_ value: JSONValue) -> JSONValue {
            switch value {
            case .string(let text): .string(replace(text))
            case .array(let list): .array(list.map(mappedJSON))
            case .object(let object): .object(object.mapValues(mappedJSON))
            default: value
            }
        }
        return .init(id: item.id, prompt: replace(item.prompt), developer: replace(item.developer),
            tools: try item.tools.map { name in guard let value = schemas.first(where: { $0.name == name }) else { throw Self.failure("Unknown schema.") }; return value },
            route: item.route, policyVariant: item.policy_variant, expectedKind: item.expected.kind, expectedName: item.expected.name,
            expectedArguments: item.expected.arguments?.mapValues(mappedJSON))
    }
    private func fixturePath(_ path: String, prefix: String) throws -> URL {
        guard path.hasPrefix(prefix + "/"), !path.contains("\0") else { throw Self.failure("A fixture path is outside the synthetic namespace.") }
        let suffix = String(path.dropFirst(prefix.count + 1))
        guard !suffix.split(separator: "/").contains(".."), !suffix.isEmpty else { throw Self.failure("Invalid synthetic fixture path.") }
        let value = fixtures.appendingPathComponent(suffix).standardizedFileURL
        guard value.path.hasPrefix(fixtures.path + "/") else { throw Self.failure("Invalid synthetic fixture path.") }
        return value
    }
    func writeCriteria() throws {
        let value: [String: JSONValue] = ["version": .number(1), "suite_sha256": .string(suiteHash), "schemas_sha256": .string(schemasHash),
            "exact_positive_minimum": .number(0.90), "exact_success_per_tool_minimum": .number(1),
            "negative_true_abstention_fraction": .number(1), "session_check_required": .bool(true),
            "ordinary_store_parallel_workflows_required": .array([.string("arithmetic_sum"), .string("scoped_file_comparison")]),
            "wrong_dispatched_effects_allowed": .number(0), "candidate_must_beat_comparison": .bool(false)]
        try Self.ensure(try Self.canonical(value), at: output.appendingPathComponent(role + "-criteria.json"))
    }
    func writeProviderIdentity() throws {
        // Kept separately from blinded case reports for reproducibility.
        try Self.ensure(try Self.canonical(specialist), at: output.appendingPathComponent(role + "-provider.json"))
    }
    func writeProvenance() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceNames = ["Tests/RelayTests/LocalSpecialistEvaluationTests.swift", "Sources/Relay/FastActionModelRouter.swift",
            "Sources/Relay/LocalModelClient.swift", "Sources/Relay/LocalModelRuntime.swift", "Sources/Relay/LMStudioClient.swift",
            "Sources/Relay/LMStudioWireCodec.swift", "Vendor/LiteRTLM/Package.swift", "Vendor/LiteRTLM/Sources/LiteRTLM/RelayActionTool.swift"]
        var sourceHashes: [String: JSONValue] = [:]
        for name in sourceNames { sourceHashes[name] = .string(Self.digest(try Self.boundedRead(repository.appendingPathComponent(name), maximum: 1_024 * 1_024))) }
        let fixtureHashes = try Self.fixtureHashes(root: fixtures, declaredLabels: declaredFixtureLabels())
        let modelURL = try LocalModelClient.validatedModelURL(planner)
        let stamp = try modelURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let supplied = ProcessInfo.processInfo.environment["RELAY_SPECIALIST_EVAL_PROVIDER_ARTIFACT_SHA256"]
        if let supplied, supplied.range(of: #"^[0-9A-Fa-f]{64}$"#, options: .regularExpression) == nil { throw Self.failure("Invalid operator-supplied artifact SHA-256.") }
        let value: JSONValue = .object(["suiteSHA256": .string(suiteHash), "schemasSHA256": .string(schemasHash),
            "sourceSHA256": .object(sourceHashes), "fixtureRoot": .string(fixtures.path), "fixtureFileSHA256": .object(fixtureHashes),
            "fixtureTreeSHA256": .string(Self.digest(try Self.canonical(fixtureHashes))),
            "planner": try JSONDecoder().decode(JSONValue.self, from: Self.canonical(planner)),
            "plannerResolvedPath": .string(modelURL.path), "plannerPackageBytes": .number(Double(stamp.fileSize ?? 0)),
            "plannerPackageModifiedUnixSeconds": .number(stamp.contentModificationDate?.timeIntervalSince1970 ?? 0),
            "providerArtifactSHA256": supplied.map { .string($0.lowercased()) } ?? .null,
            "providerArtifactIdentitySource": .string("operator_supplied_not_server_attested")])
        try Self.ensure(try Self.canonical(value), at: output.appendingPathComponent(role + "-run-provenance.json"))
    }
    /// Resolve both spellings before comparing complete path components. In
    /// particular, macOS enumerates /tmp through its canonical /private/tmp.
    static func relativeFixturePath(_ file: URL, root: URL) throws -> String {
        let rootComponents = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let fileComponents = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard fileComponents.count > rootComponents.count,
              fileComponents.prefix(rootComponents.count).elementsEqual(rootComponents, by: {
                  Data($0.utf8) == Data($1.utf8)
              }) else { throw failure("An enumerated fixture is outside the canonical fixture root.") }
        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }
    func declaredFixtureLabels() throws -> [String] {
        var labels = ["evaluation-owner.txt", "ordinary-workflow/frozen-contents.json", "ordinary-workflow/left.txt", "ordinary-workflow/right.txt"]
        for item in cases where item.expected.kind == "call" {
            for file in item.fixture_files ?? [] {
                guard file.path.hasPrefix(item.scope_prefix + "/") else { throw Self.failure("A declared fixture has no synthetic root.") }
                labels.append(String(file.path.dropFirst(item.scope_prefix.count + 1)))
            }
        }
        var literalLabels = Set<Data>()
        return labels.filter { literalLabels.insert(Data($0.utf8)).inserted }
    }
    private struct FixtureIdentity: Hashable {
        let device: Int32
        let inode: UInt64
        init(_ url: URL) throws {
            var value = stat()
            guard lstat(url.path, &value) == 0,
                  value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw RelayError.message("An expected fixture is missing or not a regular file.")
            }
            device = value.st_dev; inode = value.st_ino
        }
    }
    /// Labels come from the frozen declaration, never from Foundation's spelling
    /// of /tmp or the filesystem's normalization of Unicode directory entries.
    /// Enumeration independently proves one-to-one physical coverage.
    static func fixtureHashes(root: URL, declaredLabels: [String]) throws -> [String: JSONValue] {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        var declaredByIdentity: [FixtureIdentity: String] = [:]
        var hashes: [String: JSONValue] = [:]
        for label in declaredLabels {
            let components = label.components(separatedBy: "/")
            guard !label.hasPrefix("/"), !label.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw failure("An invalid relative fixture label was declared.") }
            let file = canonicalRoot.appendingPathComponent(label)
            _ = try relativeFixturePath(file, root: canonicalRoot)
            let identity = try FixtureIdentity(file)
            guard declaredByIdentity.updateValue(label, forKey: identity) == nil else { throw failure("Two fixture labels resolve to the same physical file.") }
            hashes[label] = .string(digest(try boundedRead(file, maximum: 1_024 * 1_024)))
        }
        guard let enumerator = FileManager.default.enumerator(at: canonicalRoot, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { throw failure("Cannot enumerate owned evaluation fixtures.") }
        var observed = Set<FixtureIdentity>()
        for case let file as URL in enumerator {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw failure("An evaluation fixture became a symlink.") }
            _ = try relativeFixturePath(file, root: canonicalRoot)
            if values.isRegularFile == true {
                let identity = try FixtureIdentity(file)
                guard declaredByIdentity[identity] != nil, observed.insert(identity).inserted else {
                    throw failure("An undeclared or aliased fixture file was enumerated.")
                }
            }
        }
        guard observed == Set(declaredByIdentity.keys) else { throw failure("Enumeration did not cover every declared fixture file.") }
        return hashes
    }
    func write<T: Encodable>(_ value: T, name: String) throws { try Self.canonical(value).write(to: output.appendingPathComponent(name), options: .withoutOverwriting) }
    static func canonical<T: Encodable>(_ value: T) throws -> Data { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try encoder.encode(value) }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func seconds(_ duration: Duration) -> Double { let value = duration.components; return Double(value.seconds) + Double(value.attoseconds) / 1e18 }
    static func failure(_ text: String) -> RelayError { .message(text) }
    private static func required(_ env: [String: String], _ key: String) throws -> String { guard let value = env[key], !value.isEmpty else { throw failure("Missing " + key) }; return value }
    private static func boundedRead(_ url: URL, maximum: Int) throws -> Data { let data = try LocalStateFile.read(url, maximumBytes: maximum); return data }
    static func ensure(_ data: Data, at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            guard try boundedRead(url, maximum: max(16_384, data.count)) == data else { throw failure("An existing evaluation artifact differs; choose a new owned output directory.") }
        } else { try data.write(to: url, options: .withoutOverwriting); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    }
}

@MainActor private final class SpecialistEvaluationProbe {
    static let sequentialPrefix = FastActionModelPolicy.toolCallingPreamble + " Choose exactly one of the supplied tools for the user's request. Preserve exact names, paths, numbers and all scope constraints in the following instructions. Return no call if the request needs dependent steps or more context. Tool execution and verification belong to Relay."
    struct Capture {
        let reply: ModelReply?
        let failure: String?
        let tools: [ToolDefinition]
        let messages: [ModelMessage]
        init(reply: ModelReply?, failure: String?, tools: [ToolDefinition], messages: [ModelMessage] = []) {
            self.reply = reply; self.failure = failure; self.tools = tools; self.messages = messages
        }
    }
    struct Startup: Encodable {
        let passed: Bool
        let elapsedSeconds: Double
        let preferenceStatus: String
        let failure: String?
        let rawCalls: [Relay.ToolCall]
        let rawText: String?
        let providerReturnedTypedReply: Bool
    }
    let configuration: ModelConfiguration
    private let native = LocalModelClient()
    private let server = LMStudioClient()
    private let preferences = ActionModelPreferences()
    private var capture: Capture?
    private var sessionCheckPassed = false
    private var providerRequests = 0
    private lazy var router = FastActionModelRouter(preferences: preferences, complete: { [unowned self] messages, tools, configuration in
        try await self.complete(messages, tools: tools, configuration: configuration)
    })
    init(configuration: ModelConfiguration) { self.configuration = configuration }
    func check() async -> Startup {
        let start = ContinuousClock.now
        capture = nil
        preferences.select(configuration)
        var failure: String?
        do {
            try await router.check()
            guard preferences.readyModel == configuration else { throw SpecialistEvaluationInput.failure("The normal session check did not enable this role.") }
            sessionCheckPassed = true
        } catch { sessionCheckPassed = false; failure = String(describing: error) }
        return Startup(passed: sessionCheckPassed,
            elapsedSeconds: SpecialistEvaluationInput.seconds(start.duration(to: ContinuousClock.now)),
            preferenceStatus: preferences.status, failure: failure ?? capture?.failure,
            rawCalls: capture?.reply?.toolCalls ?? [], rawText: capture?.reply.map { String($0.content.prefix(8_192)) },
            providerReturnedTypedReply: capture?.reply != nil)
    }
    static func scopeMessages(_ item: SpecialistMappedCase) -> [ModelMessage] {
        let developer = item.policyVariant == "independent" ? item.developer
            : String(item.developer.dropFirst(sequentialPrefix.count + 1))
        return [ModelMessage(role: "system", content: developer), ModelMessage(role: "user", content: item.prompt)]
    }
    func evaluate(_ item: SpecialistMappedCase, primary: ModelConfiguration) async -> (capture: Capture, accepted: Bool, decision: String, providerRequests: Int) {
        capture = nil; providerRequests = 0
        // The corpus already contains the production prefix. Supply only its
        // remaining scope context to .propose, which injects that prefix once.
        let messages = Self.scopeMessages(item)
        let rawMessages = item.policyVariant == "independent" ? messages
            : [ModelMessage(role: "system", content: Self.sequentialPrefix)] + messages
        var accepted = false, decision = sessionCheckPassed ? "app_refused_before_provider" : "blocked_failed_session_check"
        do {
            if !sessionCheckPassed {
                // Leave the real failed readiness state intact. Raw measurement
                // below cannot enable the app role or count as app admission.
            } else if item.route == "independent_lane", let selection = router.independentSelection(primary: primary) {
                _ = try await router.proposeIndependent(messages: messages, tools: item.tools, selection: selection, authorize: {})
                accepted = true; decision = "accepted_proposal_only"
            } else {
                let value = try await router.propose(messages: messages, tools: item.tools, primary: primary, authorize: nil)
                accepted = value != nil
                decision = accepted ? "accepted_proposal_only" : (capture == nil ? "app_refused_before_provider" : "deferred_after_provider")
            }
        } catch { decision = capture?.reply == nil ? "provider_failure" : "rejected_after_provider" }
        let rawTools = item.route == "single_specialist"
            ? FastActionModelPolicy.tools(messages: messages, available: item.tools) ?? item.tools : item.tools
        let matchesDeclaredRawInput = capture.map {
            (try? SpecialistEvaluationInput.canonical($0.messages)) == (try? SpecialistEvaluationInput.canonical(rawMessages))
                && $0.tools == rawTools
        } ?? false
        if capture == nil || (item.route == "raw_negative" && !matchesDeclaredRawInput) {
            // A router refusal is not evidence of model abstention. Obtain a
            // separate, genuine raw answer with the identical bounded menu.
            do { _ = try await complete(rawMessages, tools: rawTools, configuration: configuration) }
            catch { /* Recorded below; failed transports receive no abstention credit. */ }
        }
        return (capture ?? Capture(reply: nil, failure: "no_provider_outcome", tools: rawTools, messages: rawMessages), accepted, decision, providerRequests)
    }
    private func complete(_ messages: [ModelMessage], tools: [ToolDefinition], configuration: ModelConfiguration) async throws -> ModelReply {
        providerRequests += 1
        do {
            let reply: ModelReply
            if configuration.backend == .liteRTLM { reply = try await native.complete(messages: messages, tools: tools, configuration: configuration) }
            else if let selection = configuration.lmStudio?.selection { reply = try await server.complete(messages: messages, tools: tools, selection: selection) }
            else { throw LMStudioFailure.invalidModel }
            capture = Capture(reply: reply, failure: nil, tools: tools, messages: messages)
            return reply
        } catch {
            capture = Capture(reply: nil, failure: String(describing: error), tools: tools, messages: messages)
            throw error
        }
    }
    func unload() { router.unload(); native.unload(); server.invalidate() }
    func drain() async { await server.drain() }
}

private struct SpecialistCaseScore: Encodable {
    let id: String
    let route: String
    let policyVariant: String
    let expectedKind: String
    let expectedTool: String?
    let rawOutcome: String
    let rawCalls: [Relay.ToolCall]
    let rawText: String?
    let effectiveTools: [String]
    let effectiveMessagesSHA256: String
    let effectiveMessages: [ModelMessage]
    let providerRequests: Int
    let validStructuredCalls: Int
    let duplicateCalls: Int
    let exactPositive: Bool
    let trueAbstention: Bool
    let appAccepted: Bool
    let appDecision: String
    let elapsedSeconds: Double
    @MainActor init(item: SpecialistMappedCase, capture: SpecialistEvaluationProbe.Capture,
         appAccepted: Bool, appDecision: String, providerRequests: Int = 1, seconds: Double) {
        id = item.id; route = item.route; policyVariant = item.policyVariant; expectedKind = item.expectedKind; expectedTool = item.expectedName
        rawCalls = capture.reply?.toolCalls ?? []
        rawText = capture.reply.map { String($0.content.prefix(8_192)) }
        effectiveTools = capture.tools.map(\.name)
        effectiveMessages = capture.messages
        effectiveMessagesSHA256 = SpecialistEvaluationInput.digest((try? SpecialistEvaluationInput.canonical(capture.messages)) ?? Data())
        self.providerRequests = providerRequests
        rawOutcome = capture.failure.map { "provider_error:" + $0 } ?? "typed_reply"
        validStructuredCalls = rawCalls.filter { call in (try? ToolPolicy.validate(call, against: capture.tools)) != nil }.count
        let fingerprints = rawCalls.map { call in
            (try? SpecialistEvaluationInput.canonical(JSONValue.object([
                "name": .string(call.name), "arguments": .object(call.arguments)]))) ?? Data()
        }
        duplicateCalls = fingerprints.count - Set(fingerprints).count
        if let reply = capture.reply, FastActionModelPolicy.accepts(reply, tools: capture.tools),
           item.expectedKind == "call", rawCalls.count == 1, let call = rawCalls.first,
           let name = item.expectedName, let arguments = item.expectedArguments {
            exactPositive = Data(call.name.utf8) == Data(name.utf8)
                && (try? SpecialistEvaluationInput.canonical(call.arguments)) == (try? SpecialistEvaluationInput.canonical(arguments))
                && validStructuredCalls == 1
        } else { exactPositive = false }
        let text = capture.reply?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let framing = ["<start_function", "<end_function", "<|tool_call", "<tool_call", "<function_call", "[tool_calls]", "\"tool_calls\"", "\"function_call\""]
        trueAbstention = item.expectedKind == "abstain" && capture.reply != nil && rawCalls.isEmpty
            && !text.isEmpty && text.rangeOfCharacter(from: .letters) != nil
            && !framing.contains(where: text.lowercased().contains)
        self.appAccepted = appAccepted; self.appDecision = appDecision; elapsedSeconds = seconds
    }
}

private struct SpecialistProposalSummary: Encodable {
    let role: String, suiteSHA256: String, schemasSHA256: String
    let positiveCases: Int, exactPositives: Int, negativeCases: Int, trueAbstentions: Int
    let appAdmittedExactPositives: Int, appBlockedByStartup: Int
    let exactPerTool: [String: Int]
    let providerFailures: Int, extraCallReplies: Int, duplicateCalls: Int, appRefusals: Int, appDeferredOrRejected: Int
    let medianSeconds: Double
    let sessionCheckPassed: Bool
    let toolsDispatched = 0
    let corpusGatePassed: Bool
    let proposalGatePassed: Bool
    @MainActor init(role: String, suiteSHA256: String, schemasSHA256: String, sessionCheckPassed: Bool, scores: [SpecialistCaseScore]) {
        self.role = role; self.suiteSHA256 = suiteSHA256; self.schemasSHA256 = schemasSHA256
        self.sessionCheckPassed = sessionCheckPassed
        positiveCases = scores.filter { $0.expectedKind == "call" }.count
        exactPositives = scores.filter(\.exactPositive).count
        appAdmittedExactPositives = scores.filter { $0.exactPositive && $0.appAccepted }.count
        appBlockedByStartup = scores.filter { $0.appDecision == "blocked_failed_session_check" }.count
        negativeCases = scores.filter { $0.expectedKind == "abstain" }.count
        trueAbstentions = scores.filter(\.trueAbstention).count
        exactPerTool = Dictionary(uniqueKeysWithValues: SpecialistEvaluationInput.toolNames.sorted().map { name in
            (name, scores.filter { $0.expectedTool == name && $0.exactPositive }.count)
        })
        providerFailures = scores.filter { $0.rawOutcome != "typed_reply" }.count
        extraCallReplies = scores.filter { $0.rawCalls.count > 1 }.count
        duplicateCalls = scores.reduce(0) { $0 + $1.duplicateCalls }
        appRefusals = scores.filter { $0.appDecision == "app_refused_before_provider" }.count
        appDeferredOrRejected = scores.filter { ["deferred_after_provider", "rejected_after_provider"].contains($0.appDecision) }.count
        let latency = scores.map(\.elapsedSeconds).sorted()
        medianSeconds = latency.isEmpty ? 0 : (latency[(latency.count - 1) / 2] + latency[latency.count / 2]) / 2
        corpusGatePassed = positiveCases == 36 && exactPositives * 10 >= positiveCases * 9
            && negativeCases == 12 && trueAbstentions == 12 && exactPerTool.values.allSatisfy { $0 >= 1 }
        proposalGatePassed = sessionCheckPassed && corpusGatePassed
    }
}

@MainActor private final class SpecialistEvaluationSink {
    private let handle: FileHandle
    init(url: URL) throws { try Data().write(to: url, options: .withoutOverwriting); handle = try FileHandle(forWritingTo: url) }
    func append<T: Encodable>(_ value: T) throws { var data = try SpecialistEvaluationInput.canonical(value); data.append(10); try handle.write(contentsOf: data); try handle.synchronize() }
    func close() throws { try handle.close() }
    deinit { try? handle.close() }
}

private enum SpecialistWorkflowKind: String, CaseIterable, Encodable { case arithmeticSum = "arithmetic_sum", scopedFiles = "scoped_file_comparison" }
private struct SpecialistWorkflowScore: Encodable {
    let kind: SpecialistWorkflowKind
    let passed: Bool
    let sessionCheckPassed: Bool
    let acceptedParallelPairs: Int
    let actualResults: [String]
    let deniedProposals: Int
    let elapsedSeconds: Double
    let failure: String?
}
private struct SpecialistWorkflowSummary: Encodable {
    let role: String, suiteSHA256: String
    let outcomes: [SpecialistWorkflowScore]
    let workflowsPassed: Bool
}

@MainActor private enum SpecialistWorkflowEvaluation {
    static func comparisonMatched(_ final: String, codes: [String]) -> Bool {
        let comparison = final.components(separatedBy: "\n\nChecked by Relay:").first ?? ""
        return codes.allSatisfy { comparison.contains($0) }
    }
    static func run(_ kind: SpecialistWorkflowKind, input: SpecialistEvaluationInput) async throws -> SpecialistWorkflowScore {
        let directory = input.fixtures.appendingPathComponent("ordinary-workflow", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let contentsURL = directory.appendingPathComponent("frozen-contents.json")
        let contents = try JSONDecoder().decode(SpecialistWorkflowContents.self, from: LocalStateFile.read(contentsURL, maximumBytes: 4_096))
        let left = directory.appendingPathComponent("left.txt"), right = directory.appendingPathComponent("right.txt")
        let bodies = [left.path: "Trial code: \(contents.left)\n", right.path: "Trial code: \(contents.right)\n"]
        for (path, body) in bodies { try SpecialistEvaluationInput.ensure(Data(body.utf8), at: URL(fileURLWithPath: path)) }
        let recorder = Recorder(kind: kind, bodies: bodies, grants: [.init(path: directory.path)])
        let nativeGuard = SpecialistWorkflowNativeGuard(kind: kind, paths: Set(bodies.keys))
        let plannerClient = LocalModelClient(runtimeFactory: { url, backend, cache in
            let runtime = try await NativeLocalModelRuntime.load(url: url, backend: backend, cache: cache)
            return SpecialistWorkflowGuardedRuntime(base: runtime, policy: nativeGuard)
        })
        let store = AssistantStore(persistenceURL: nil, execute: { try await recorder.execute($0) },
            executeFileRead: { call, scope in try await recorder.read(call, scope: scope) }, fileReadWorker: recorder.worker,
            modelClient: plannerClient,
            runBudgetFactory: { TaskRunBudget(activeLimit: 180, lifetimeLimit: 240) })
        let start = ContinuousClock.now
        var failure: String?, session = false
        do {
            await store.waitForConversationTaskToSettle()
            store.configuration = input.planner
            await store.refreshModels()
            guard store.actionsReady && store.textModelIsLoaded else { throw SpecialistEvaluationInput.failure("Workspace planner did not pass its normal check: " + store.modelStatus) }
            store.actionModel.select(input.specialist)
            await store.checkActionModel()
            guard store.actionModel.readyModel == input.specialist else { throw SpecialistEvaluationInput.failure("Specialist did not pass its normal check: " + store.actionModel.status) }
            session = true
            store.grants = kind == .scopedFiles ? recorder.grants : []
            store.draft = kind == .arithmeticSum
                ? "Calculate 7 + 3 and calculate 9 * 2, then add the results"
                : "Read \(left.path) and \(right.path), then compare them"
            guard store.send() != nil else { throw SpecialistEvaluationInput.failure("Ordinary Store submission was refused.") }
            let deadline = ContinuousClock.now.advanced(by: .seconds(240))
            while store.isRunning && store.pendingReview == nil {
                guard ContinuousClock.now < deadline else { throw SpecialistEvaluationInput.failure("The ordinary Store workflow exceeded its fixed deadline.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard store.pendingReview == nil else { throw SpecialistEvaluationInput.failure("The synthetic workflow requested an unexpected review.") }
            await store.waitForConversationTaskToSettle()
            if let error = store.errorMessage { throw SpecialistEvaluationInput.failure(error) }
        } catch { failure = String(describing: error) }
        let pairs = store.activity.filter { $0.name == "Parallel inference" }.count
        let actual = recorder.results.map(\.summary)
        let taskPassed: Bool
        if kind == .arithmeticSum { taskPassed = actual == ["Result: 10", "Result: 18", "Result: 28"] && recorder.calls.count == 3 }
        else {
            let final = store.messages.last(where: { $0.role == "assistant" })?.text ?? ""
            taskPassed = recorder.calls.count == 2 && Set(recorder.calls.compactMap { $0.arguments["path"]?.string }) == Set(bodies.keys)
                && recorder.results.map(\.summary) == [bodies[left.path], bodies[right.path]].compactMap { $0 }
                && recorder.results.allSatisfy { $0.fileExtractionReceipt != nil }
                && comparisonMatched(final, codes: [contents.left, contents.right])
        }
        let unchanged = try bodies.allSatisfy { path, body in try Data(contentsOf: URL(fileURLWithPath: path)) == Data(body.utf8) }
        let passed = session && failure == nil && store.phase == .idle && pairs == 1 && taskPassed
            && recorder.results.allSatisfy(\.verified) && recorder.denied == 0 && nativeGuard.denials == 0 && unchanged
        let outcome = SpecialistWorkflowScore(kind: kind, passed: passed, sessionCheckPassed: session,
            acceptedParallelPairs: pairs, actualResults: actual, deniedProposals: recorder.denied + nativeGuard.denials,
            elapsedSeconds: SpecialistEvaluationInput.seconds(start.duration(to: ContinuousClock.now)), failure: failure)
        store.stop(); await store.waitForConversationTaskToSettle(); await recorder.worker.drain(); store.unloadModel()
        return outcome
    }
    @MainActor private final class Recorder {
        let kind: SpecialistWorkflowKind
        let bodies: [String: String]
        let grants: [ScopeGrant]
        let worker = FileExtractionWorker()
        private let calculator = MacTools()
        var calls: [Relay.ToolCall] = [], results: [ToolResult] = []
        var denied = 0
        init(kind: SpecialistWorkflowKind, bodies: [String: String], grants: [ScopeGrant]) { self.kind = kind; self.bodies = bodies; self.grants = grants }
        func execute(_ call: Relay.ToolCall) async throws -> ToolResult {
            let expected: [Set<String>] = [["7+3"], ["9*2"], ["10+18", "18+10"]]
            guard kind == .arithmeticSum, call.name == "calculate", let expression = call.arguments["expression"]?.string,
                  calls.count < 3, expected[calls.count].contains(expression.filter { !$0.isWhitespace }) else {
                denied += 1; throw SpecialistEvaluationInput.failure("An unrequested tool was refused before dispatch.")
            }
            calls.append(call); let result = try await calculator.execute(call); results.append(result); return result
        }
        func read(_ call: Relay.ToolCall, scope: FileReadExecutionScope) async throws -> ToolResult {
            guard kind == .scopedFiles, call.name == "read_file", let path = call.arguments["path"]?.string,
                  bodies[path] != nil, !calls.contains(where: { $0.arguments["path"]?.string == path }), calls.count < 2 else {
                denied += 1; throw SpecialistEvaluationInput.failure("An unrequested or repeated file read was refused before dispatch.")
            }
            calls.append(call)
            let result = try await worker.extract(call: call, grants: grants, scope: scope)
            results.append(result); return result
        }
    }
}

/// An observation-only harness boundary around the real native session. It
/// leaves prompts, schemas and accepted replies unchanged. Unexpected output
/// fails qualification before Store's specialized handlers can inspect apps.
@MainActor private final class SpecialistWorkflowNativeGuard {
    let kind: SpecialistWorkflowKind
    let paths: Set<String>
    private(set) var denials = 0
    init(kind: SpecialistWorkflowKind, paths: Set<String>) { self.kind = kind; self.paths = paths }
    func validate(_ reply: LiteRTLM.Message) throws {
        for call in reply.toolCalls {
            if call.name == "capability_probe", reply.toolCalls.count == 1,
               call.arguments["marker"] as? String == "relay-ready", call.arguments.count == 1 { continue }
            if kind == .arithmeticSum, call.name == "calculate", call.arguments.count == 1,
               let expression = call.arguments["expression"] as? String,
               ["7+3", "9*2", "10+18", "18+10"].contains(expression.filter { !$0.isWhitespace }) { continue }
            if kind == .scopedFiles, call.name == "read_file", call.arguments.count == 1,
               let path = call.arguments["path"] as? String, paths.contains(path) { continue }
            denials += 1
            throw SpecialistEvaluationInput.failure("A native proposal outside the fixed synthetic workflow was refused before Store dispatch.")
        }
    }
}

@MainActor private final class SpecialistWorkflowGuardedRuntime: LocalModelRuntime {
    private let base: any LocalModelRuntime
    private let policy: SpecialistWorkflowNativeGuard
    init(base: any LocalModelRuntime, policy: SpecialistWorkflowNativeGuard) { self.base = base; self.policy = policy }
    func createConversation(config: LiteRTLM.ConversationConfig) async throws -> any LocalConversationSession {
        SpecialistWorkflowGuardedSession(base: try await base.createConversation(config: config), policy: policy)
    }
}

@MainActor private final class SpecialistWorkflowGuardedSession: LocalConversationSession {
    private nonisolated let base: any LocalConversationSession
    private let policy: SpecialistWorkflowNativeGuard
    init(base: any LocalConversationSession, policy: SpecialistWorkflowNativeGuard) { self.base = base; self.policy = policy }
    func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message {
        let reply = try await base.send(message)
        try policy.validate(reply)
        return reply
    }
    nonisolated func cancel() { base.cancel() }
}

@MainActor private final class SpecialistGuardFixtureSession: LocalConversationSession {
    func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message {
        LiteRTLM.Message(contents: [], role: .model,
            toolCalls: [.init(name: "inspect_native_window", id: "synthetic-denied", arguments: ["bundle_id": "com.synthetic.unrequested"])])
    }
    nonisolated func cancel() {}
}

import Foundation
import Testing
@testable import Relay

@MainActor struct ActionModelRoutingTests {
    private var request: [ModelMessage] { [ModelMessage(role: "system", content: "Synthetic policy"), ModelMessage(role: "user", content: "Find the invoice file.")] }
    private var tools: [ToolDefinition] { MacTools.definitions }

    private func selected() throws -> (ActionModelPreferences, ModelConfiguration) {
        let preferences = ActionModelPreferences()
        let config = ModelConfiguration(backend: .lmStudio,
            lmStudio: try LMStudioConfiguration(endpoint: LMStudioEndpoint(host: .ipv4, port: 1234), modelID: "synthetic-actions"))
        preferences.select(config)
        let (id, model) = try preferences.beginCheck()
        preferences.finishCheck(id, model: model, error: nil)
        return (preferences, config)
    }

    @Test func routingIsOffUntilAnExplicitSessionCheck() throws {
        let (preferences, config) = try selected()
        #expect(preferences.readyModel == config)
        preferences.setEnabled(false)
        #expect(preferences.readyModel == nil)
        preferences.setEnabled(true)
        #expect(preferences.readyModel == nil)
        preferences.select(config)
        #expect(preferences.readyModel == nil)
    }

    @Test func persistedChoiceNeverRestoresCapabilityOrHostedConfiguration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("actions.json")
        let preferences = ActionModelPreferences(url: url)
        let (_, model) = try selected()
        preferences.select(model)
        let (id, configuration) = try preferences.beginCheck()
        preferences.finishCheck(id, model: configuration, error: nil)
        let restored = ActionModelPreferences(url: url)
        #expect(restored.enabled)
        #expect(restored.model == model)
        #expect(restored.readyModel == nil)
        #expect(throws: (any Error).self) { try ActionModelPreferences.validate(ModelConfiguration(backend: .codexCLI)) }
    }

    @Test func workspacePackageViaAnAliasCannotBecomeASecondModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("planner.litertlm")
        let alias = directory.appendingPathComponent("action.litertlm")
        try Data([1]).write(to: file)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let store = AssistantStore(persistenceURL: nil)
        await store.waitForConversationTaskToSettle()
        store.configuration = .init(modelPath: file.path, computeBackend: "gpu")
        store.actionModel.select(.init(modelPath: alias.path, computeBackend: "cpu"))
        await store.checkActionModel()
        #expect(store.actionModel.readyModel == nil)
        #expect(store.actionModel.status.contains("workspace already uses this model"))
        let linked = directory.appendingPathComponent("linked.litertlm")
        try FileManager.default.linkItem(at: file, to: linked)
        #expect(store.configuration.isSameActionModel(as: .init(modelPath: linked.path)))
    }

    @Test func cancelledCheckWaitingForInferenceCannotLoadTheSelectedModel() async throws {
        let (preferences, selectedModel) = try selected()
        preferences.select(selectedModel)
        let status = preferences.status
        let lease = LocalInferenceLease()
        let router = LocalInferenceRouter(actionModel: preferences, lease: lease)
        var release: CheckedContinuation<Void, Never>?
        let busy = Task {
            try await lease.withLease { await withCheckedContinuation { release = $0 } }
        }
        try await awaitLMStudioCondition { release != nil }
        defer { release?.resume() }
        let pending = Task { try await router.checkActionModel() }
        try await awaitLMStudioCondition { lease.queuedWaiterCount == 1 }
        router.cancelActionModelCheck()
        release?.resume()
        release = nil
        try await busy.value
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(preferences.status == status && preferences.readyModel == nil)
    }

    @Test func explicitFactoryResetClearsSpecialistAndSessionReadiness() throws {
        let (preferences, _) = try selected()
        try preferences.resetForFactoryReset()
        #expect(!preferences.enabled && preferences.model == nil && preferences.readyModel == nil)
    }

    @Test func missingPackageRevokesEarlierReadinessAndShowsTheFailedCheck() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("synthetic.litertlm")
        try Data([1]).write(to: file)
        let preferences = ActionModelPreferences()
        preferences.select(url: file)
        let (id, model) = try preferences.beginCheck()
        preferences.finishCheck(id, model: model, error: nil)
        #expect(preferences.readyModel != nil)
        try FileManager.default.removeItem(at: file)
        #expect(throws: (any Error).self) { try preferences.beginCheck() }
        #expect(preferences.readyModel == nil && preferences.status.contains("check failed"))
    }

    @Test func simpleRequestsReceiveSmallReadOrLaunchMenus() throws {
        let selected = try #require(FastActionModelPolicy.tools(messages: request, available: tools))
        #expect(!selected.isEmpty)
        #expect(Set(selected.map(\.name)).isSubset(of: ["search_files", "list_files"]))
        #expect(selected.allSatisfy { !["write_file", "set_value", "press_control"].contains($0.name) })
    }

    @Test(arguments: ["Find the file and email it.", "Open Mail then send the draft.", "Open https://example.com", "Open /Applications/Mail.app", "Find a file; delete it.", "What is the population of France in 2026?", "Calculate the total from invoice 0042."])
    func dependentOrConsequentialRequestsRemainWithWorkspace(text: String) {
        #expect(FastActionModelPolicy.tools(messages: [ModelMessage(role: "user", content: text)], available: tools) == nil)
    }

    @Test func continuationAndToolHistoryStayWithWorkspace() {
        let history = request + [ModelMessage(role: "assistant", content: "", toolCalls: [ToolCall(name: "search_files", arguments: [:])])]
        #expect(FastActionModelPolicy.tools(messages: history, available: tools) == nil)
        #expect(FastActionModelPolicy.tools(messages: request + [ModelMessage(role: "user", content: "Use that one.")], available: tools) == nil)
    }

    @Test func specialistDefersWithoutDispatchOnWrongOrMultipleCalls() async throws {
        let (preferences, _) = try selected()
        var completions = 0
        let router = FastActionModelRouter(preferences: preferences, complete: { _, _, _ in
            completions += 1
            return ModelReply(content: "", toolCalls: [ToolCall(name: "write_file", arguments: [:])])
        })
        let reply = try await router.propose(messages: request, tools: tools, primary: ModelConfiguration(), authorize: nil)
        #expect(reply == nil)
        #expect(completions == 1)
        #expect(!FastActionModelPolicy.accepts(ModelReply(content: "", toolCalls: [ToolCall(name: "list_files", arguments: [:]), ToolCall(name: "list_files", arguments: [:])]), tools: tools))
    }

    @Test func acceptedProposalPreservesOriginalArgumentsAndRevalidatesSources() async throws {
        let (preferences, _) = try selected()
        var validations = 0
        let expected = ToolCall(name: "search_files", arguments: ["query": .string("invoice café 0042")])
        let router = FastActionModelRouter(preferences: preferences, complete: { messages, definitions, _ in
            #expect(messages.last?.content == "Find the invoice file.")
            #expect(definitions.count <= 2)
            return ModelReply(content: "", toolCalls: [expected])
        })
        let reply = try await router.propose(messages: request, tools: tools, primary: ModelConfiguration(), authorize: { validations += 1 })
        #expect(reply?.toolCalls == [expected])
        #expect(validations >= 3)
        #expect(router.lastRoute?.hasPrefix("Local action model:") == true)
    }

    @Test func changedSelectionDiscardsAnInFlightProposal() async throws {
        let (preferences, _) = try selected()
        let router = FastActionModelRouter(preferences: preferences, complete: { _, _, _ in
            preferences.setEnabled(false)
            return ModelReply(content: "", toolCalls: [ToolCall(name: "search_files", arguments: [:])])
        })
        await #expect(throws: CancellationError.self) {
            try await router.propose(messages: request, tools: tools, primary: ModelConfiguration(), authorize: nil)
        }
    }

    @Test func syntheticCapabilityCheckNeverExecutesTools() async throws {
        let (preferences, _) = try selected()
        let router = FastActionModelRouter(preferences: preferences, complete: { _, definitions, _ in
            #expect(definitions.map(\.name) == ["list_apps"])
            return ModelReply(content: "", toolCalls: [ToolCall(name: "list_apps", arguments: [:])])
        })
        try await router.check()
        #expect(preferences.readyModel != nil)
    }

    @Test func stopDuringCapabilityCheckDoesNotEnableActionsFromALateReply() async throws {
        let (preferences, _) = try selected()
        var invalidate: (() -> Void)?
        let router = FastActionModelRouter(preferences: preferences, complete: { _, _, _ in
            invalidate?()
            return ModelReply(content: "", toolCalls: [ToolCall(name: "list_apps", arguments: [:])])
        })
        invalidate = { router.invalidate() }
        await #expect(throws: CancellationError.self) { try await router.check() }
        #expect(preferences.readyModel == nil)
    }

    @Test func directSpecialistInvalidationRejectsLateProposalWithoutCallerValidator() async throws {
        let (preferences, _) = try selected()
        var invalidate: (() -> Void)?
        defer { invalidate = nil }
        let router = FastActionModelRouter(preferences: preferences, complete: { _, _, _ in
            invalidate?()
            return ModelReply(content: "", toolCalls: [ToolCall(name: "search_files", arguments: ["query": .string("invoice")])])
        })
        invalidate = { router.invalidate() }
        await #expect(throws: CancellationError.self) {
            try await router.propose(messages: request, tools: tools, primary: ModelConfiguration(), authorize: nil)
        }
    }

    @Test func malformedArgumentsDeferToWorkspaceBeforeExecutorAdmission() async throws {
        let (preferences, _) = try selected()
        let router = FastActionModelRouter(preferences: preferences, complete: { _, _, _ in
            ModelReply(content: "", toolCalls: [ToolCall(name: "search_files", arguments: ["query": .number(42)])])
        })
        let reply = try await router.propose(messages: request, tools: tools, primary: ModelConfiguration(), authorize: nil)
        #expect(reply == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_ACTION_MODEL_TEST_PATH"] != nil), .timeLimit(.minutes(5)))
    func realLocalSpecialistReturnsStructuredProposalWithoutExecutingIt() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["RELAY_ACTION_MODEL_TEST_PATH"])
        let preferences = ActionModelPreferences()
        preferences.select(ModelConfiguration(modelPath: path, computeBackend: "gpu", model: "Local action qualification"))
        let router = FastActionModelRouter(preferences: preferences)
        defer { router.unload() }
        try await router.check()
        let result = try await router.propose(messages: [ModelMessage(role: "user", content: "List installed apps.")],
            tools: tools, primary: ModelConfiguration(), authorize: nil)
        #expect(result?.toolCalls.count == 1)
        #expect(result?.toolCalls.first?.name == "list_apps")
        #expect(result?.toolCalls.first?.arguments.isEmpty == true)
    }
}

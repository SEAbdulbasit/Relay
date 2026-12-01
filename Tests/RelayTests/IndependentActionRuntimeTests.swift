import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay

@MainActor struct IndependentActionRuntimeTests {
    private var system: ModelMessage { .init(role: "system", content: "Propose one supplied tool. Relay executes tools.") }

    @Test func actualClientsOverlapButTheNextExternalCallerWaitsForBothSettlements() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // Workspace preparation selects and loads the primary before chat runs.
        // A caller changing selection uses the existing settling admission rules.
        try await fixture.router.load(configuration: fixture.primaryConfiguration)
        let pending = Task {
            try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                                                               configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.primary.started == 1 && fixture.specialist.started == 1 }
        #expect(fixture.lease.isBusy)
        let queued = Task {
            try await fixture.router.complete(messages: [.init(role: "user", content: "Synthetic ordinary request")],
                tools: [], configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.lease.queuedWaiterCount == 1 }
        fixture.specialist.release()
        try await awaitLMStudioCondition { fixture.specialist.settled == 1 }
        #expect(fixture.primary.started == 1 && fixture.lease.isBusy)
        fixture.primary.release()
        let result = try #require(try await pending.value)
        #expect(result.toolCalls == fixture.plan.lanes.map(\.expectedCall))
        _ = try await queued.value
        #expect(fixture.primary.started == 2 && !fixture.lease.isBusy)
    }

    @Test func invalidationKeepsBothNativeSessionsOwnedUntilTheyActuallySettle() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var finished = false
        let pending = Task {
            defer { finished = true }
            return try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                                                                      configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.primary.started == 1 && fixture.specialist.started == 1 }
        fixture.router.invalidateConversation()
        #expect(fixture.primary.cancelled.value > 0 && fixture.specialist.cancelled.value > 0)
        await #expect(throws: LocalInferenceFailure.busy) {
            try await fixture.router.fork().complete(messages: [.init(role: "user", content: "Synthetic request")],
                tools: [], configuration: fixture.primaryConfiguration)
        }
        fixture.primary.release()
        try await awaitLMStudioCondition { fixture.primary.settled == 1 }
        #expect(!finished && fixture.lease.isBusy)
        fixture.specialist.release()
        await #expect(throws: CancellationError.self) { try await pending.value }
        await fixture.router.drain()
        #expect(finished && !fixture.lease.isBusy && fixture.router.lastPlanningRoute == nil)
    }

    @Test func aRejectedBranchCancelsItsPeerAndDefersOnlyAfterThatPeerSettles() async throws {
        let fixture = try Fixture(invalidSpecialist: true)
        defer { fixture.cleanup() }
        var finished = false
        let pending = Task {
            defer { finished = true }
            return try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                                                                      configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.primary.started == 1 && fixture.specialist.started == 1 }
        fixture.specialist.release()
        try await awaitLMStudioCondition { fixture.primary.cancelled.value > 0 }
        #expect(!finished && fixture.lease.isBusy)
        fixture.primary.release()
        #expect(try await pending.value == nil)
        #expect(finished && !fixture.lease.isBusy && fixture.router.lastPlanningRoute == nil)
    }

    @Test func taskCancellationDoesNotReleaseTheOuterLeaseBeforeBothSendsSettle() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var finished = false
        let pending = Task {
            defer { finished = true }
            return try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                                                                      configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.primary.started == 1 && fixture.specialist.started == 1 }
        pending.cancel()
        try await awaitLMStudioCondition { fixture.primary.cancelled.value > 0 && fixture.specialist.cancelled.value > 0 }
        fixture.specialist.release()
        try await awaitLMStudioCondition { fixture.specialist.settled == 1 }
        #expect(!finished && fixture.lease.isBusy)
        fixture.primary.release()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(finished && !fixture.lease.isBusy && fixture.router.lastPlanningRoute == nil)
    }

    @Test func replacingTheSpecialistAfterItsReplyStillRevokesTheEntirePendingPair() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let pending = Task {
            try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                                                               configuration: fixture.primaryConfiguration)
        }
        try await awaitLMStudioCondition { fixture.primary.started == 1 && fixture.specialist.started == 1 }
        fixture.specialist.release()
        try await awaitLMStudioCondition { fixture.specialist.settled == 1 }
        fixture.preferences.setEnabled(false)
        fixture.primary.release()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(fixture.router.lastPlanningRoute == nil)
    }

    @Test func samePackageOrSameClientCannotBeAdmittedAsTwoIndependentRuntimes() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.preferences.select(fixture.primaryConfiguration)
        let (id, config) = try fixture.preferences.beginCheck()
        fixture.preferences.finishCheck(id, model: config, error: nil)
        #expect(try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
            configuration: fixture.primaryConfiguration) == nil)
        #expect(fixture.primary.started == 0 && fixture.specialist.started == 0)

        fixture.preferences.select(fixture.specialistConfiguration)
        let (secondID, secondConfig) = try fixture.preferences.beginCheck()
        fixture.preferences.finishCheck(secondID, model: secondConfig, error: nil)
        let sharedClient = LocalModelClient(runtimeFactory: { _,_,_ in fixture.primary })
        let router = LocalInferenceRouter(embedded: sharedClient, actionModel: fixture.preferences, actionModelClient: sharedClient)
        #expect(try await router.proposeIndependentActions(plan: fixture.plan, system: system,
            configuration: fixture.primaryConfiguration) == nil)
        #expect(fixture.primary.started == 0)
    }

    @Test func revokedSourceNeverReachesEitherNativeClient() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        await #expect(throws: CancellationError.self) {
            try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                configuration: fixture.primaryConfiguration, sourceAuthorization: { throw CancellationError() })
        }
        #expect(fixture.primary.started == 0 && fixture.specialist.started == 0)
    }

    @Test func commandLinePlannersKeepTheirExistingSequentialSessionPath() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        for backend in [LocalBackend.codexCLI, .claudeCLI] {
            #expect(try await fixture.router.proposeIndependentActions(plan: fixture.plan, system: system,
                configuration: .init(backend: backend)) == nil)
        }
        #expect(fixture.primary.started == 0 && fixture.specialist.started == 0 && !fixture.lease.isBusy)
    }

    @Test func theSameLoopbackModelAcrossAPIsIsOneSelectionButMatchingNamesOnDistinctServersAreAllowed() throws {
        let preferences = ActionModelPreferences()
        preferences.select(.init(backend: .lmStudio,
            lmStudio: try .init(endpoint: LMStudioEndpoint(port: 1234), modelID: "synthetic-shared-model")))
        let (id, checked) = try preferences.beginCheck()
        preferences.finishCheck(id, model: checked, error: nil)
        let router = FastActionModelRouter(preferences: preferences)
        let same = ModelConfiguration(backend: .customResponses, customResponses: try .init(
            baseURL: "http://127.0.0.1:1234/v1/responses", modelID: "synthetic-shared-model"))
        #expect(router.independentSelection(primary: same) == nil)
        let otherServer = ModelConfiguration(backend: .customResponses, customResponses: try .init(
            baseURL: "http://127.0.0.1:2345/v1", modelID: "synthetic-shared-model"))
        #expect(router.independentSelection(primary: otherServer) != nil)
        let otherModel = ModelConfiguration(backend: .customResponses, customResponses: try .init(
            baseURL: "http://127.0.0.1:1234/v1", modelID: "synthetic-distinct-model"))
        #expect(router.independentSelection(primary: otherModel) != nil)
        let remote = ModelConfiguration(backend: .customResponses, customResponses: try .init(
            baseURL: "https://synthetic.example/v1", modelID: "synthetic-shared-model", uploadsApproved: true))
        #expect(router.independentSelection(primary: remote) != nil)
    }

    @Test(arguments: [false, true])
    func explicitlyApprovedCloudPrimaryOverlapsLocalInferenceAndRechecksSourceBeforeCommit(_ revoke: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let remote = LMStudioIntegrationFixture()
        await remote.setMode(.calculate); await remote.hold()
        let credentials = OpenRouterCredentials(read: { Data("SYNTHETIC-PAIRED-PROVIDER-KEY".utf8) }, write: { _ in })
        let router = LocalInferenceRouter(openRouter: OpenRouterClient(transport: remote.transport, credentials: credentials),
            actionModel: fixture.preferences, actionModelClient: LocalModelClient(runtimeFactory: { _,_,_ in fixture.specialist }))
        let configuration = ModelConfiguration(backend: .openRouter,
            openRouter: try .init(modelID: "synthetic-server-model", uploadsApproved: true))
        let plan = try #require(IndependentActionPlan.make(messages: [.init(role: "user", content: "Calculate 6*7 and calculate 3+3.")],
            available: MacTools.definitions, grants: []))
        let source = SourceState()
        let pending = Task {
            try await router.proposeIndependentActions(plan: plan, system: system, configuration: configuration,
                sourceAuthorization: {
                    source.validations += 1
                    guard source.current else { throw CancellationError() }
                })
        }
        do {
            try await awaitLMStudioCondition { await remote.requests.count == 1 && fixture.specialist.started == 1 }
            fixture.specialist.release()
            try await awaitLMStudioCondition { fixture.specialist.settled == 1 }
            source.current = !revoke
            await remote.release()
            if revoke {
                await #expect(throws: CancellationError.self) { try await pending.value }
                #expect(router.lastPlanningRoute == nil)
            } else {
                let reply = try #require(try await pending.value)
                #expect(reply.toolCalls == plan.lanes.map(\.expectedCall))
                #expect(router.lastPlanningRoute?.hasPrefix("Parallel planning:") == true)
            }
            let requests = await remote.requests
            #expect(source.validations >= 3 && requests.count == 1)
            #expect(requests[0].url == OpenRouterClient.completionsURL)
            #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-PAIRED-PROVIDER-KEY")
            #expect(fixture.primary.started == 0)
            await router.drain()
        } catch {
            pending.cancel(); fixture.specialist.release(); await remote.release()
            _ = await pending.result; await router.drain(); throw error
        }
        router.unload()
    }

    @MainActor private final class SourceState {
        var current = true
        var validations = 0
    }

    @MainActor private final class Fixture {
        let directory: URL
        let primaryConfiguration: ModelConfiguration
        let specialistConfiguration: ModelConfiguration
        let preferences = ActionModelPreferences()
        let lease = LocalInferenceLease()
        let plan: IndependentActionPlan
        let primary: HeldRuntime
        let specialist: HeldRuntime
        let router: LocalInferenceRouter

        init(invalidSpecialist: Bool = false) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-independent-runtime-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let primaryURL = directory.appendingPathComponent("primary.litertlm")
            let specialistURL = directory.appendingPathComponent("specialist.litertlm")
            try Data([1]).write(to: primaryURL)
            try Data([2]).write(to: specialistURL)
            primaryConfiguration = .init(modelPath: primaryURL.path)
            specialistConfiguration = .init(modelPath: specialistURL.path)
            preferences.select(specialistConfiguration)
            let (id, model) = try preferences.beginCheck()
            preferences.finishCheck(id, model: model, error: nil)
            plan = try #require(IndependentActionPlan.make(messages: [.init(role: "user", content: "Calculate 2+2 and calculate 3+3.")],
                available: MacTools.definitions, grants: []))
            primary = HeldRuntime(expression: "2+2")
            specialist = HeldRuntime(expression: "3+3", invalidReply: invalidSpecialist)
            let primary = primary, specialist = specialist
            router = LocalInferenceRouter(embedded: LocalModelClient(runtimeFactory: { _,_,_ in primary }),
                actionModel: preferences, actionModelClient: LocalModelClient(runtimeFactory: { _,_,_ in specialist }), lease: lease)
        }

        func cleanup() {
            primary.release(); specialist.release()
            router.unload()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

@MainActor private final class HeldRuntime: LocalModelRuntime {
    let expression: String
    let invalidReply: Bool
    let cancelled = HeldCancellationCount()
    var started = 0
    var settled = 0
    private var continuation: CheckedContinuation<Void, Never>?
    init(expression: String, invalidReply: Bool = false) { self.expression = expression; self.invalidReply = invalidReply }
    func createConversation(config: LiteRTLM.ConversationConfig) async throws -> any LocalConversationSession {
        #expect(!config.automaticToolCalling)
        return Session(runtime: self)
    }
    func release() { continuation?.resume(); continuation = nil }
    private func send() async -> LiteRTLM.Message {
        started += 1
        if started == 1 { await withCheckedContinuation { continuation = $0 } }
        settled += 1
        if started > 1 { return .init("Synthetic ordinary answer", role: .model) }
        return .init(contents: [], role: .model, toolCalls: [
            .init(name: invalidReply ? "list_apps" : "calculate", id: "synthetic-provider-id",
                  arguments: invalidReply ? [:] : ["expression": expression])
        ])
    }
    @MainActor private final class Session: LocalConversationSession {
        let runtime: HeldRuntime
        nonisolated let cancelled: HeldCancellationCount
        init(runtime: HeldRuntime) { self.runtime = runtime; cancelled = runtime.cancelled }
        func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message { await runtime.send() }
        nonisolated func cancel() { cancelled.increment() }
    }
}

nonisolated private final class HeldCancellationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

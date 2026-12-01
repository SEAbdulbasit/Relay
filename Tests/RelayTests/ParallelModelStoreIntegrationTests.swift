import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay
@testable import RelayJournal

/// These tests enter through ordinary Store.send, use the real router and native
/// client adapter, and execute only Relay's real bounded arithmetic parser or
/// explicitly selected, synthetic temporary text-file reads.
/// Scripted native sessions make overlap and dependency ordering observable.
@Suite(.serialized)
@MainActor struct ParallelModelStoreIntegrationTests {
    @Test func ordinarySendOverlapsTwoProposalsAndDispatchesOnlyAfterBothValidate() async throws {
        let primary = ParallelStoreNativeRuntime(holdFirst: true) { index, invocation in
            if index == 0 { return Self.calls(["7 + 3"]) }
            #expect(invocation.observations.contains { $0.summary == "Result: 10" && $0.verified })
            #expect(invocation.observations.contains { $0.summary == "Result: 18" && $0.verified })
            return LiteRTLM.Message("The calculations are 10 and 18.", role: .model)
        }
        let specialist = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.calls(["9 * 2"]) }
        try await withFixture(primary: primary, specialist: specialist) { fixture in
            fixture.store.draft = "Calculate 7 + 3 and calculate 9 * 2"
            _ = try #require(fixture.store.send())
            try await awaitLMStudioCondition { primary.invocations.count == 1 && specialist.invocations.count == 1 }
            #expect(primary.invocations[0].text == "Calculate 7 + 3")
            #expect(specialist.invocations[0].text == "Calculate 9 * 2")
            #expect(fixture.recorder.calls.isEmpty)
            #expect(!fixture.store.activity.contains { $0.name == "Parallel inference" })
            primary.release()
            for _ in 0..<50 { await Task.yield() }
            #expect(fixture.recorder.calls.isEmpty, "A single completed branch must not dispatch a partial pair.")
            specialist.release()
            await fixture.store.waitForConversationTaskToSettle()
            Self.expectFinished(fixture, expressions: ["7 + 3", "9 * 2"], summaries: ["Result: 10", "Result: 18"])
            #expect(fixture.store.activity.filter { $0.name == "Parallel inference" }.count == 1)
            #expect(specialist.invocations.count == 1)
        }
    }

    @Test func dependentRequestWaitsForActualFirstResultAndNeverUsesSpecialist() async throws {
        let primary = ParallelStoreNativeRuntime { index, invocation in
            if index == 0 { return Self.calls(["7 + 3"]) }
            if index == 1 {
                #expect(invocation.observations.contains { $0.summary == "Result: 10" && $0.verified })
                return Self.calls(["10 * 2"])
            }
            #expect(invocation.observations.contains { $0.summary == "Result: 20" && $0.verified })
            return LiteRTLM.Message("The first result is 10; multiplying it by 2 gives 20.", role: .model)
        }
        let specialist = ParallelStoreNativeRuntime { _, _ in
            Issue.record("A dependent request must not be sent to the independent specialist.")
            throw RelayError.message("Unexpected specialist inference")
        }
        try await withFixture(primary: primary, specialist: specialist) { fixture in
            fixture.recorder.holdFirstReturn = true
            fixture.store.draft = "Calculate 7 + 3 then multiply the result by 2"
            _ = try #require(fixture.store.send())
            try await awaitLMStudioCondition { fixture.recorder.calls.count == 1 }
            #expect(primary.invocations.count == 1 && specialist.invocations.isEmpty)
            #expect(fixture.recorder.results.isEmpty)
            fixture.recorder.release()
            await fixture.store.waitForConversationTaskToSettle()
            Self.expectFinished(fixture, expressions: ["7 + 3", "10 * 2"], summaries: ["Result: 10", "Result: 20"])
            #expect(!fixture.store.activity.contains { $0.name == "Parallel inference" })
            #expect(specialist.invocations.isEmpty)
        }
    }

    @Test func independentCalculationsOverlapBeforeWorkspaceSynthesizesTheirActualResults() async throws {
        let primary = ParallelStoreNativeRuntime(holdFirst: true) { index, invocation in
            if index == 0 { return Self.calls(["7 + 3"]) }
            if index == 1 {
                #expect(invocation.observations.contains { $0.summary == "Result: 10" && $0.verified })
                #expect(invocation.observations.contains { $0.summary == "Result: 18" && $0.verified })
                return Self.calls(["10 + 18"])
            }
            #expect(invocation.observations.contains { $0.summary == "Result: 28" && $0.verified })
            return LiteRTLM.Message("The calculations give 10 and 18; their sum is 28.", role: .model)
        }
        let specialist = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.calls(["9 * 2"]) }
        try await withFixture(primary: primary, specialist: specialist) { fixture in
            fixture.store.draft = "Calculate 7 + 3 and calculate 9 * 2, then add the results"
            _ = try #require(fixture.store.send())
            try await awaitLMStudioCondition { primary.invocations.count == 1 && specialist.invocations.count == 1 }
            #expect(fixture.recorder.calls.isEmpty)
            primary.release(); specialist.release()
            await fixture.store.waitForConversationTaskToSettle()
            Self.expectFinished(fixture, expressions: ["7 + 3", "9 * 2", "10 + 18"],
                summaries: ["Result: 10", "Result: 18", "Result: 28"])
            #expect(fixture.store.activity.filter { $0.name == "Parallel inference" }.count == 1)
            #expect(specialist.invocations.count == 1)
        }
    }

    @Test func twoScopedFileProposalsReachComparisonWithActualVerifiedBodiesAndDistinctReceipts() async throws {
        let sources = FileManager.default.temporaryDirectory.appendingPathComponent("relay-parallel-read-sources-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sources) }
        let firstFile = sources.appendingPathComponent("draft.txt"), secondFile = sources.appendingPathComponent("approved.txt")
        let firstBody = "SYNTHETIC_DRAFT_\(UUID().uuidString)\nStatus: draft.\n"
        let secondBody = "SYNTHETIC_APPROVED_\(UUID().uuidString)\nStatus: approved.\n"
        try Data(firstBody.utf8).write(to: firstFile)
        try Data(secondBody.utf8).write(to: secondFile)
        let objective = "Read \(firstFile.path) and \(secondFile.path), then compare them"
        let primary = ParallelStoreNativeRuntime(holdFirst: true) { index, invocation in
            if index == 0 { return Self.readCall(firstFile.path) }
            let reads = invocation.observations.filter { $0.name == "read_file" }
            #expect(reads.count == 2 && reads.allSatisfy(\.verified))
            #expect(reads.contains { $0.summary.contains(firstBody) })
            #expect(reads.contains { $0.summary.contains(secondBody) })
            #expect(Set(reads.map(\.id)).count == 2 && reads.allSatisfy { !$0.id.isEmpty && !$0.evidence.isEmpty })
            #expect(invocation.contextText.contains(objective), "Synthesis retains the original comparison request after the two actual reads.")
            return LiteRTLM.Message("Comparison: the first selected source is draft; the second selected source is approved.", role: .model)
        }
        let specialist = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.readCall(secondFile.path) }
        try await withFixture(primary: primary, specialist: specialist, productionFileReads: true) { fixture in
            fixture.store.grants = [.init(path: sources.path)]
            fixture.store.draft = objective
            let submission = try #require(fixture.store.send())
            #expect(await submission.waitForAcknowledgment() == .saved)
            try await awaitLMStudioCondition { primary.invocations.count == 1 && specialist.invocations.count == 1 }
            #expect(primary.invocations[0].text.contains(firstFile.path) && !primary.invocations[0].text.contains(secondFile.path))
            #expect(specialist.invocations[0].text.contains(secondFile.path) && !specialist.invocations[0].text.contains(firstFile.path))
            #expect(!fixture.store.activity.contains { $0.name == "read_file" })
            primary.release(); specialist.release()
            await fixture.store.waitForConversationTaskToSettle()
            #expect(fixture.store.errorMessage == nil, Comment(rawValue: fixture.store.errorMessage ?? ""))
            #expect(fixture.store.phase == .idle && fixture.store.pendingReview == nil)
            #expect(primary.invocations.count == 2 && specialist.invocations.count == 1)
            #expect(fixture.store.activity.filter { $0.name == "Parallel inference" }.count == 1)
            #expect(fixture.store.activity.filter { $0.name == "read_file" && $0.status == "verified" }.count == 2)
            #expect(fixture.recorder.calls.isEmpty, "File reads must use the ordinary scoped production executor, not the arithmetic fixture override.")
            #expect(fixture.store.messages.last?.text.contains("draft") == true && fixture.store.messages.last?.text.contains("approved") == true)
            let firstAfter = try Data(contentsOf: firstFile), secondAfter = try Data(contentsOf: secondFile)
            #expect(firstAfter == Data(firstBody.utf8) && secondAfter == Data(secondBody.utf8))

            let history = try #require(fixture.fileHistory)
            let journal = try await history.journalForTesting(), scope = try await journal.scope()
            var records: [JournalRecord] = [], cursor: JournalCursor?
            repeat {
                let page = try await journal.page(after: cursor, expectedScope: scope)
                records += page.records; cursor = page.hasLater ? page.cursor : nil
            } while cursor != nil
            let intents = records.compactMap { record -> JournalIntent? in
                if case .intent(let intent) = record.event.payload, intent.toolName == "read_file" { return intent }
                return nil
            }
            #expect(intents.count == 2 && Set(intents.map(\.invocationID)).count == 2)
            let synthesis = try #require(primary.invocations.dropFirst().first)
            let observedIDs = Set(synthesis.observations.filter { $0.name == "read_file" }.map { Data($0.id.utf8) })
            #expect(Set(intents.map { $0.toolCallID.bytes }) == observedIDs,
                    "The two actual parser results retain their distinct durable invocation identities at synthesis.")
            let returns = records.compactMap { record -> JournalToolOutcome? in
                if case .result(let result) = record.event.payload, intents.contains(where: { $0.invocationID == result.invocationID }) { return result }
                return nil
            }
            #expect(returns.count == 2 && returns.allSatisfy { $0.kind == .returnedVerified })
        }
    }

    @Test func invalidBranchFallsBackWithoutPublishingOrDispatchingTheValidHalf() async throws {
        let primary = ParallelStoreNativeRuntime(holdFirst: true) { index, _ in
            if index == 0 { return Self.calls(["7 + 3"]) }
            if index == 1 { return Self.calls(["7 + 3", "9 * 2"]) }
            return LiteRTLM.Message("The calculations are 10 and 18.", role: .model)
        }
        let specialist = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.calls(["9 * 3"]) }
        try await withFixture(primary: primary, specialist: specialist) { fixture in
            fixture.store.draft = "Calculate 7 + 3 and calculate 9 * 2"
            _ = try #require(fixture.store.send())
            try await awaitLMStudioCondition { primary.invocations.count == 1 && specialist.invocations.count == 1 }
            #expect(fixture.recorder.calls.isEmpty)
            primary.release(); specialist.release()
            await fixture.store.waitForConversationTaskToSettle()
            Self.expectFinished(fixture, expressions: ["7 + 3", "9 * 2"], summaries: ["Result: 10", "Result: 18"])
            #expect(!fixture.store.activity.contains { $0.name == "Parallel inference" })
            #expect(primary.invocations.count >= 3 && specialist.invocations.count == 1)
        }
    }

    @Test func stopWhileBothBranchesArePendingRejectsTheirLateProposals() async throws {
        let primary = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.calls(["7 + 3"]) }
        let specialist = ParallelStoreNativeRuntime(holdFirst: true) { _, _ in Self.calls(["9 * 2"]) }
        try await withFixture(primary: primary, specialist: specialist) { fixture in
            fixture.store.draft = "Calculate 7 + 3 and calculate 9 * 2"
            _ = try #require(fixture.store.send())
            try await awaitLMStudioCondition { primary.invocations.count == 1 && specialist.invocations.count == 1 }
            fixture.store.stop()
            primary.release()
            for _ in 0..<50 { await Task.yield() }
            #expect(fixture.recorder.calls.isEmpty)
            specialist.release()
            await fixture.store.waitForConversationTaskToSettle()
            #expect(fixture.store.phase == .stopped)
            #expect(fixture.recorder.calls.isEmpty && fixture.recorder.results.isEmpty)
            #expect(primary.cancellations.value > 0 && specialist.cancellations.value > 0)
            #expect(!fixture.store.activity.contains { $0.name == "Parallel inference" })
        }
    }

    private func withFixture(primary: ParallelStoreNativeRuntime, specialist: ParallelStoreNativeRuntime,
                             productionFileReads: Bool = false,
                             body: (ParallelStoreFixture) async throws -> Void) async throws {
        let fixture = try ParallelStoreFixture(primary: primary, specialist: specialist, productionFileReads: productionFileReads)
        await fixture.prepare()
        do { try await body(fixture) }
        catch { await fixture.close(); throw error }
        await fixture.close()
    }

    private static func calls(_ expressions: [String]) -> LiteRTLM.Message {
        LiteRTLM.Message(contents: [], role: .model,
            toolCalls: expressions.map { LiteRTLM.ToolCall(name: "calculate", id: "", arguments: ["expression": $0]) })
    }

    private static func readCall(_ path: String) -> LiteRTLM.Message {
        LiteRTLM.Message(contents: [], role: .model,
            toolCalls: [LiteRTLM.ToolCall(name: "read_file", id: "", arguments: ["path": path])])
    }

    private static func expectFinished(_ fixture: ParallelStoreFixture, expressions: [String], summaries: [String]) {
        #expect(fixture.store.errorMessage == nil, Comment(rawValue: fixture.store.errorMessage ?? ""))
        #expect(fixture.store.phase == .idle && fixture.store.pendingReview == nil)
        #expect(fixture.recorder.calls.map { $0.arguments["expression"]?.string ?? "" } == expressions)
        #expect(fixture.recorder.results.map(\.summary) == summaries)
        let allVerified = fixture.recorder.results.allSatisfy { $0.verified }
        #expect(allVerified)
        #expect(fixture.store.activity.filter { $0.name == "calculate" && $0.status == "verified" }.count == expressions.count)
    }
}

/// Run alone with its filter, using already-provisioned packages or an explicitly
/// chosen, already-running literal-loopback specialist. This gate checks the
/// Store path and real calculator/scoped-file outcomes, not kernel overlap or a speedup.
/// It starts no server, performs no downloads, and uses no user files or remote tools.
@Suite(.serialized)
@MainActor struct RealParallelModelStoreQualificationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_PARALLEL_FILE_QUALIFICATION"] == "1"
        && ProcessInfo.processInfo.environment["RELAY_PARALLEL_PLANNER_PATH"] != nil
        && (ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_PATH"] != nil
            || ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_PORT"] != nil
            || ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_MODEL"] != nil)), .timeLimit(.minutes(10)))
    func pairedLocalModelsReadTwoScopedSyntheticFilesAndCompareTheirVerifiedContents() async throws {
        let environment = ProcessInfo.processInfo.environment
        let primaryPath = try #require(environment["RELAY_PARALLEL_PLANNER_PATH"])
        let specialist = try configuredSpecialist(environment)
        let created = FileManager.default.temporaryDirectory.appendingPathComponent("relay-real-parallel-files-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: created) }
        let directory = try ToolPolicy.canonicalURL(created.path)
        let sources = directory.appendingPathComponent("selected-sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let first = sources.appendingPathComponent("a.txt"), second = sources.appendingPathComponent("b.txt")
        let firstCode = "ALPHA-" + String(UUID().uuidString.prefix(6))
        let secondCode = "BRAVO-" + String(UUID().uuidString.prefix(6))
        let firstBody = "Trial code: \(firstCode)\n", secondBody = "Trial code: \(secondCode)\n"
        try Data(firstBody.utf8).write(to: first)
        try Data(secondBody.utf8).write(to: second)
        let grants = [ScopeGrant(path: sources.path)]
        let worker = FileExtractionWorker(extractionTimeout: .seconds(10), validationTimeout: .seconds(10))
        let recorder = RealParallelFileReadRecorder(paths: [first.path, second.path], grants: grants, worker: worker)
        let history = AssistantConversationHistory(stateURL: directory.appendingPathComponent("qualification-history.json"))
        let store = AssistantStore(persistenceURL: nil, conversationHistory: history,
            execute: { try recorder.denyOtherTool($0) },
            executeFileRead: { call, scope in try await recorder.read(call, scope: scope) }, fileReadWorker: worker)
        do {
            await store.waitForConversationTaskToSettle()
            store.configuration = .init(modelPath: primaryPath, computeBackend: "gpu", model: "File qualification planner")
            await store.refreshModels()
            try #require(store.actionsReady && store.textModelIsLoaded, Comment(rawValue: store.modelStatus))
            store.actionModel.select(specialist)
            await store.checkActionModel()
            try #require(store.actionModel.readyModel != nil, Comment(rawValue: store.actionModel.status))
            store.grants = grants
            let started = ContinuousClock.now
            store.draft = "Read \(first.path) and \(second.path), then compare them"
            let submission = try #require(store.send())
            #expect(await submission.waitForAcknowledgment() == .saved)
            let deadline = started.advanced(by: .seconds(240))
            while store.isRunning && store.pendingReview == nil {
                guard ContinuousClock.now < deadline else {
                    throw RelayError.message("The paired file-read qualification exceeded its four-minute task budget.")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard store.pendingReview == nil else { throw RelayError.message("Synthetic selected-file reads unexpectedly requested another access or action review.") }
            await store.waitForConversationTaskToSettle()
            #expect(store.errorMessage == nil, Comment(rawValue: store.errorMessage ?? ""))
            #expect(store.phase == .idle && store.pendingReview == nil)
            #expect(store.activity.filter { $0.name == "Parallel inference" }.count == 1)
            #expect(recorder.calls.map { $0.arguments["path"]?.string ?? "" } == [first.path, second.path])
            #expect(recorder.results.map(\.summary) == [firstBody, secondBody])
            let allVerifiedWithActualReceipts = recorder.results.allSatisfy { $0.verified && $0.fileExtractionReceipt != nil }
            #expect(recorder.results.count == 2 && allVerifiedWithActualReceipts)
            #expect(Set(recorder.calls.map(\.id)).count == 2)
            #expect(recorder.deniedTools.isEmpty)
            #expect(store.activity.filter { $0.name == "read_file" && $0.status == "verified" }.count == 2)
            let final = try #require(store.messages.last(where: { $0.role == "assistant" })?.text)
            // The app appends checked tool summaries below the model answer.
            // Their copied source values cannot earn a synthesis pass.
            let comparison = final.components(separatedBy: "\n\nChecked by Relay:").first ?? ""
            let comparisonMatched = comparison.contains(firstCode) && comparison.contains(secondCode)
            #expect(comparisonMatched,
                    "The model comparison itself must reflect both exact one-line trial codes; appended tool evidence is excluded.")
            let firstAfter = try Data(contentsOf: first), secondAfter = try Data(contentsOf: second)
            #expect(firstAfter == Data(firstBody.utf8) && secondAfter == Data(secondBody.utf8))
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: sources.path)) == ["a.txt", "b.txt"])
            #expect(store.grants == grants && grants.allSatisfy { !$0.writable })
            let dispatchedNames = try await journalToolNames(history)
            #expect(dispatchedNames == ["read_file", "read_file"], "No extra action, read or workflow-catalog call belongs to this exact qualification.")
            let elapsed = started.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000
            print("Paired production file qualification: specialist=\(specialist.localModelDisplayName), elapsedSeconds=\(seconds), acceptedParallelRoutes=\(store.activity.filter { $0.name == "Parallel inference" }.count), reads=\(recorder.calls.count), verified=\(recorder.results.filter(\.verified).count), comparisonMatched=\(comparisonMatched), deniedOtherTools=\(recorder.deniedTools.count), finalPhase=\(store.phase.rawValue). Synthetic scoped files only; no kernel-overlap or performance claim.")
        } catch {
            store.stop(); await store.waitForConversationTaskToSettle(); await worker.drain()
            store.unloadModel(); try? await history.close(); throw error
        }
        store.stop(); await store.waitForConversationTaskToSettle(); await worker.drain()
        store.unloadModel(); try await history.close()
    }

    private func configuredSpecialist(_ environment: [String: String]) throws -> ModelConfiguration {
        let portText = environment["RELAY_PARALLEL_SPECIALIST_PORT"], modelID = environment["RELAY_PARALLEL_SPECIALIST_MODEL"]
        if let path = environment["RELAY_PARALLEL_SPECIALIST_PATH"] {
            try #require(portText == nil && modelID == nil, "Choose an embedded package or one explicit loopback specialist.")
            let backend = environment["RELAY_PARALLEL_SPECIALIST_BACKEND"] ?? "gpu"
            try #require(["cpu", "gpu"].contains(backend))
            return .init(modelPath: path, computeBackend: backend, model: "File qualification specialist")
        }
        let rawPort = try #require(portText, "Specify the local specialist port.")
        let port = try #require(Int(rawPort))
        let model = try #require(modelID, "Specify the local specialist's exact model identifier.")
        return .init(backend: .lmStudio,
                     lmStudio: try LMStudioConfiguration(endpoint: LMStudioEndpoint(host: .ipv4, port: port), modelID: model))
    }

    private func journalToolNames(_ history: AssistantConversationHistory) async throws -> [String] {
        let journal = try await history.journalForTesting(), scope = try await journal.scope()
        var names: [String] = [], cursor: JournalCursor?
        repeat {
            let page = try await journal.page(after: cursor, expectedScope: scope)
            names += page.records.compactMap { record in
                if case .intent(let intent) = record.event.payload { return intent.toolName }
                return nil
            }
            cursor = page.hasLater ? page.cursor : nil
        } while cursor != nil
        return names
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_PARALLEL_PLANNER_PATH"] != nil
        && (ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_PATH"] != nil
            || ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_PORT"] != nil
            || ProcessInfo.processInfo.environment["RELAY_PARALLEL_SPECIALIST_MODEL"] != nil)), .timeLimit(.minutes(10)))
    func pairedLocalModelsCompleteIndependentCalculationsAndDependentSumThroughOrdinarySend() async throws {
        let environment = ProcessInfo.processInfo.environment
        let primaryPath = try #require(environment["RELAY_PARALLEL_PLANNER_PATH"])
        let specialist: ModelConfiguration
        let specialistBackend: String
        let serverPort = environment["RELAY_PARALLEL_SPECIALIST_PORT"]
        let serverModel = environment["RELAY_PARALLEL_SPECIALIST_MODEL"]
        if let path = environment["RELAY_PARALLEL_SPECIALIST_PATH"] {
            try #require(serverPort == nil && serverModel == nil, "Choose either an embedded package or an explicit loopback specialist.")
            specialistBackend = environment["RELAY_PARALLEL_SPECIALIST_BACKEND"] ?? "gpu"
            try #require(["cpu", "gpu"].contains(specialistBackend), "The specialist backend must be cpu or gpu.")
            specialist = .init(modelPath: path, computeBackend: specialistBackend, model: "Synthetic qualification specialist")
        } else {
            let portText = try #require(serverPort, "Specify the running local specialist's explicit port.")
            let model = try #require(serverModel, "Specify the running local specialist's exact model identifier.")
            let port = try #require(Int(portText))
            let endpoint = try LMStudioEndpoint(host: .ipv4, port: port)
            let selected = try LMStudioConfiguration(endpoint: endpoint, modelID: model)
            specialist = .init(backend: .lmStudio, lmStudio: selected)
            specialistBackend = "literal-loopback"
        }
        let recorder = ParallelStoreDispatchRecorder()
        let store = AssistantStore(persistenceURL: nil, execute: { try await recorder.execute($0) })
        await store.waitForConversationTaskToSettle()
        defer { store.unloadModel() }
        store.configuration = .init(modelPath: primaryPath, computeBackend: "gpu", model: "Synthetic qualification planner")
        await store.refreshModels()
        try #require(store.actionsReady && store.textModelIsLoaded, Comment(rawValue: store.modelStatus))
        store.actionModel.select(specialist)
        await store.checkActionModel()
        try #require(store.actionModel.readyModel != nil, Comment(rawValue: store.actionModel.status))
        let start = ContinuousClock.now
        store.draft = "Calculate 7 + 3 and calculate 9 * 2, then add the results"
        _ = try #require(store.send())
        let deadline = start.advanced(by: .seconds(240))
        while store.isRunning && store.pendingReview == nil {
            if ContinuousClock.now >= deadline {
                store.stop()
                await store.waitForConversationTaskToSettle()
                throw RelayError.message("The paired local Store qualification exceeded its four-minute task budget.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        if store.pendingReview != nil {
            store.stop()
            await store.waitForConversationTaskToSettle()
            throw RelayError.message("Synthetic calculator work unexpectedly requested another tool or access review.")
        }
        await store.waitForConversationTaskToSettle()
        #expect(store.errorMessage == nil, Comment(rawValue: store.errorMessage ?? ""))
        #expect(store.phase == .idle)
        #expect(store.activity.filter { $0.name == "Parallel inference" }.count == 1)
        #expect(recorder.calls.count == 3)
        #expect(recorder.calls.prefix(2).map { $0.arguments["expression"]?.string ?? "" } == ["7 + 3", "9 * 2"])
        #expect(recorder.results.map(\.summary) == ["Result: 10", "Result: 18", "Result: 28"])
        let allVerified = recorder.results.allSatisfy { $0.verified }
        #expect(allVerified)
        let elapsed = start.duration(to: ContinuousClock.now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000
        print("Paired production Store qualification: specialistBackend=\(specialistBackend), elapsedSeconds=\(seconds), acceptedParallelRoutes=\(store.activity.filter { $0.name == "Parallel inference" }.count), dispatched=\(recorder.calls.count), verified=\(recorder.results.filter(\.verified).count), finalPhase=\(store.phase.rawValue). Synthetic arithmetic only; no comparative performance claim.")
    }
}

/// The real qualification delegates only its two exact requests to the actual
/// production parser/worker, preserving process-only extraction receipts. All
/// other proposed tools are refused before any application or remote effect.
@MainActor private final class RealParallelFileReadRecorder {
    private let paths: [String]
    private let worker: FileExtractionWorker
    private let tools = MacTools()
    private(set) var calls: [Relay.ToolCall] = []
    private(set) var results: [ToolResult] = []
    private(set) var deniedTools: [String] = []
    init(paths: [String], grants: [ScopeGrant], worker: FileExtractionWorker) {
        self.paths = paths; self.worker = worker; tools.grants = grants
    }
    func read(_ call: Relay.ToolCall, scope: FileReadExecutionScope) async throws -> ToolResult {
        guard call.name == "read_file", Set(call.arguments.keys) == ["path"], calls.count < paths.count,
              let path = call.arguments["path"]?.string, Data(path.utf8) == Data(paths[calls.count].utf8) else {
            deniedTools.append(call.name)
            throw RelayError.message("This qualification permits only its two exact, ordered synthetic source reads.")
        }
        try scope.validateCurrent(call: call)
        calls.append(call)
        let result = try await tools.execute(call, fileReadScope: scope, fileReadWorker: worker)
        try scope.validateCurrent(call: call)
        guard result.fileExtractionReceipt != nil else { throw RelayError.message("The actual file parser returned no extraction receipt.") }
        results.append(result)
        return result
    }
    func denyOtherTool(_ call: Relay.ToolCall) throws -> ToolResult {
        deniedTools.append(call.name)
        throw RelayError.message("This qualification refuses every tool except its two scoped synthetic file reads.")
    }
}

@MainActor private final class ParallelStoreFixture {
    let directory: URL
    let store: AssistantStore
    let primary: ParallelStoreNativeRuntime
    let specialist: ParallelStoreNativeRuntime
    let recorder: ParallelStoreDispatchRecorder
    let primaryConfiguration: ModelConfiguration
    let specialistConfiguration: ModelConfiguration
    let fileHistory: AssistantConversationHistory?

    init(primary: ParallelStoreNativeRuntime, specialist: ParallelStoreNativeRuntime, productionFileReads: Bool = false) throws {
        self.primary = primary; self.specialist = specialist
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-parallel-store-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let primaryFile = directory.appendingPathComponent("synthetic-planner.litertlm")
        let specialistFile = directory.appendingPathComponent("synthetic-specialist.litertlm")
        try Data([1]).write(to: primaryFile); try Data([2]).write(to: specialistFile)
        primaryConfiguration = .init(modelPath: primaryFile.path, computeBackend: "gpu")
        specialistConfiguration = .init(modelPath: specialistFile.path, computeBackend: "gpu")
        let recorder = ParallelStoreDispatchRecorder()
        self.recorder = recorder
        let primaryClient = LocalModelClient(runtimeFactory: { _, _, _ in primary })
        let specialistClient = LocalModelClient(runtimeFactory: { _, _, _ in specialist })
        if productionFileReads {
            let history = AssistantConversationHistory(stateURL: directory.appendingPathComponent("owned-file-history.json"))
            fileHistory = history
            store = AssistantStore(persistenceURL: nil, conversationHistory: history,
                modelClient: primaryClient, actionModelClient: specialistClient)
        } else {
            fileHistory = nil
            store = AssistantStore(persistenceURL: nil, execute: { try await recorder.execute($0) },
                modelClient: primaryClient, actionModelClient: specialistClient)
        }
    }

    func prepare() async {
        await store.waitForConversationTaskToSettle()
        store.configuration = primaryConfiguration
        store.actionsReady = true
        store.actionModel.select(specialistConfiguration)
        do {
            let (id, selected) = try store.actionModel.beginCheck()
            store.actionModel.finishCheck(id, model: selected, error: nil)
        } catch { Issue.record(error) }
    }

    func close() async {
        primary.release(); specialist.release(); recorder.release()
        store.stop()
        await store.waitForConversationTaskToSettle()
        store.unloadModel()
        if let fileHistory { try? await fileHistory.close() }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor private final class ParallelStoreDispatchRecorder {
    var calls: [Relay.ToolCall] = []
    var results: [ToolResult] = []
    var holdFirstReturn = false
    private let firstReturn = ParallelStoreGate()
    private let calculator = MacTools()

    func execute(_ call: Relay.ToolCall) async throws -> ToolResult {
        let allowed: Set<String> = ["7+3", "9*2", "10*2", "10+18", "18+10"]
        guard call.name == "calculate", let expression = call.arguments["expression"]?.string,
              allowed.contains(expression.filter { !$0.isWhitespace }), calls.count < 3 else {
            throw RelayError.message("The qualification refuses any action outside its three exact synthetic arithmetic requests.")
        }
        calls.append(call)
        if holdFirstReturn && calls.count == 1 { await firstReturn.wait() }
        try Task.checkCancellation()
        let result = try await calculator.execute(call)
        results.append(result)
        return result
    }
    func release() { firstReturn.release() }
}

@MainActor private final class ParallelStoreNativeRuntime: LocalModelRuntime {
    struct Observation { let name: String; let id: String; let summary: String; let evidence: String; let verified: Bool }
    struct Invocation { let text: String; let contextText: String; let observations: [Observation] }
    typealias Handler = @MainActor (Int, Invocation) async throws -> LiteRTLM.Message
    private let handler: Handler
    private let firstSend = ParallelStoreGate()
    private let holdFirst: Bool
    let cancellations = ParallelStoreCancellationCounter()
    var invocations: [Invocation] = []

    init(holdFirst: Bool = false, handler: @escaping Handler) {
        self.holdFirst = holdFirst; self.handler = handler
    }
    func createConversation(config: LiteRTLM.ConversationConfig) async throws -> any LocalConversationSession {
        ParallelStoreNativeSession(runtime: self, config: config, cancellations: cancellations)
    }
    func send(_ message: LiteRTLM.Message, config: LiteRTLM.ConversationConfig) async throws -> LiteRTLM.Message {
        let allMessages = config.initialMessages + [message]
        let observations = allMessages.flatMap { message in
            message.contents.compactMap { content -> Observation? in
                guard case .toolResponse(let name, let response, let id) = content else { return nil }
                let object = response as? [String: Any]
                return Observation(name: name, id: id, summary: object?["summary"] as? String ?? String(describing: response),
                    evidence: object?["evidence"] as? String ?? "",
                    verified: object?["verified"] as? Bool == true)
            }
        }
        let text = message.contents.compactMap { content -> String? in
            if case .text(let value) = content { return value }; return nil
        }.joined(separator: "\n")
        let contextText = allMessages.flatMap(\.contents).compactMap { content -> String? in
            if case .text(let value) = content { return value }; return nil
        }.joined(separator: "\n")
        let invocation = Invocation(text: text, contextText: contextText, observations: observations)
        let index = invocations.count
        guard index < 6 else { throw RelayError.message("The scripted Store qualification exceeded six workspace generations.") }
        invocations.append(invocation)
        if holdFirst && index == 0 { await firstSend.wait() }
        return try await handler(index, invocation)
    }
    func release() { firstSend.release() }
}

@MainActor private final class ParallelStoreNativeSession: LocalConversationSession {
    private let runtime: ParallelStoreNativeRuntime
    private let config: LiteRTLM.ConversationConfig
    private nonisolated let cancellations: ParallelStoreCancellationCounter
    init(runtime: ParallelStoreNativeRuntime, config: LiteRTLM.ConversationConfig,
         cancellations: ParallelStoreCancellationCounter) {
        self.runtime = runtime; self.config = config; self.cancellations = cancellations
    }
    func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message {
        try await runtime.send(message, config: config)
    }
    nonisolated func cancel() { cancellations.increment() }
}

nonisolated private final class ParallelStoreCancellationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@MainActor private final class ParallelStoreGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        let pending = waiters; waiters = []
        for waiter in pending { waiter.resume() }
    }
}

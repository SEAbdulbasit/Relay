import Foundation
import Testing
@testable import Relay

/// Scripted planning, production Store/MacTools, and independent filesystem checks.
/// No private files, network requests, or application actions are used.
@Suite(.serialized)
@MainActor
struct FlagshipBriefWorkflowTests {
    private struct Fixture {
        let root: URL, source: URL, output: URL
        let body = "Project Cedar\nReview: 12 December 2026.\nDecision: ship the offline pilot.\nOpen question: who owns support?\n"
        let brief = "# Cedar preparation brief\n\n- Review: 12 December 2026.\n- Decision: ship the offline pilot.\n- Open question: who owns support?\n"
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-flagship-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            source = root.appendingPathComponent("project.txt")
            output = root.appendingPathComponent("brief.md")
            try Data(body.utf8).write(to: source)
        }
        var grants: [ScopeGrant] { [ScopeGrant(path: root.path, writable: true)] }
        var read: ToolCall { .init(name: "read_file", arguments: ["path": .string(source.path)]) }
        var write: ToolCall { .init(name: "write_file", arguments: ["path": .string(output.path), "content": .string(brief)]) }
        var prompt: String { "Read \(source.path). Save a preparation brief with its exact review date, decision and open question to \(output.path)." }
        var canonicalOutput: String { get throws { try ToolPolicy.canonicalURL(output.path).path } }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func selectedDocumentBecomesAByteCheckedBriefThroughProductionTools() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var turns = 0
        let store = AssistantStore(persistenceURL: nil, complete: { input, _, _ in
            turns += 1
            if turns == 1 { return .init(content: "", toolCalls: [fixture.read]) }
            if turns == 2 {
                #expect(input.contains { $0.role == "tool" && $0.toolName == "read_file" && $0.content.contains("who owns support?") })
                return .init(content: "", toolCalls: [fixture.write])
            }
            return .init(content: "Saved the preparation brief with the review date, decision and open question.", toolCalls: [])
        })
        store.grants = fixture.grants; store.draft = fixture.prompt
        let ticket = try #require(store.send())
        #expect(await ticket.waitForAcknowledgment() == .saved)
        await store.waitForConversationTaskToSettle()
        #expect(store.phase == .idle && store.errorMessage == nil)
        #expect(store.pendingReview == nil)
        #expect(try Data(contentsOf: fixture.output) == Data(fixture.brief.utf8))
        #expect(store.messages.last?.artifacts == [try fixture.canonicalOutput])
        #expect(store.activity.contains { $0.name == "write_file" && $0.status == "verified" })
    }

    @Test func repeatedResumeFailureRetainsEarlierSavedArtifactWithoutRewritingIt() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var turns = 0
        let store = AssistantStore(persistenceURL: nil, complete: { _, _, _ in
            turns += 1
            if turns == 1 { return .init(content: "", toolCalls: [fixture.read]) }
            if turns == 2 { return .init(content: "", toolCalls: [fixture.write]) }
            throw RelayError.message("Synthetic connection failure after save")
        })
        store.grants = fixture.grants; store.draft = fixture.prompt
        try #require(store.send() != nil)
        await store.waitForConversationTaskToSettle()
        #expect(store.phase == .failed && store.canResumeCurrentTask)
        #expect(store.messages.last?.artifacts == [try fixture.canonicalOutput])
        let identity = try FileManager.default.attributesOfItem(atPath: fixture.output.path)[.systemFileNumber] as? NSNumber
        for _ in 0..<2 {
            store.resume(); await store.waitForConversationTaskToSettle()
            #expect(store.phase == .failed)
            #expect(store.messages.last?.artifacts == [try fixture.canonicalOutput], "A failed continuation must retain access to the file already saved by this task.")
            #expect(store.messages.last?.text.contains("not rechecked") == true)
            #expect(try Data(contentsOf: fixture.output) == Data(fixture.brief.utf8))
            #expect(try FileManager.default.attributesOfItem(atPath: fixture.output.path)[.systemFileNumber] as? NSNumber == identity)
        }
        #expect(store.activity.filter { $0.name == "write_file" && $0.status == "verified" }.count == 1)
        // Stop before the new run's asynchronous setup clears prior receipts.
        store.draft = "A separate task that must not inherit the earlier file."
        try #require(store.send() != nil)
        store.stop()
        #expect(store.messages.last?.artifacts.isEmpty == true)
        await store.waitForConversationTaskToSettle()
    }

    @Test func stopAfterSaveExposesTheArtifactAndContinueReadsItWithoutRepeatingTheWrite() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var turns = 0
        var pending: CheckedContinuation<Void, Never>?
        defer { pending?.resume() }
        let store = AssistantStore(persistenceURL: nil, complete: { input, _, _ in
            turns += 1
            switch turns {
            case 1: return .init(content: "", toolCalls: [fixture.read])
            case 2: return .init(content: "", toolCalls: [fixture.write])
            case 3:
                await withCheckedContinuation { pending = $0 }
                throw CancellationError()
            case 4:
                #expect(input.contains { $0.content.contains("freshly observing") })
                return .init(content: "", toolCalls: [.init(name: "read_file", arguments: ["path": .string(fixture.output.path)])])
            default:
                return .init(content: "The saved brief was read again. No write was repeated.", toolCalls: [])
            }
        })
        store.grants = fixture.grants; store.draft = fixture.prompt
        try #require(store.send() != nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while pending == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(pending != nil, "Planning must reach the post-save interruption point.")
        store.stop()
        #expect(store.messages.last?.artifacts == [try fixture.canonicalOutput], "Stop must expose the already saved file directly.")
        let release = pending; pending = nil; release?.resume()
        await store.waitForConversationTaskToSettle()
        #expect(store.phase == .stopped && store.canResumeCurrentTask)
        store.resume(); await store.waitForConversationTaskToSettle()
        #expect(store.phase == .idle && store.errorMessage == nil)
        #expect(store.messages.last?.artifacts == [try fixture.canonicalOutput])
        #expect(try Data(contentsOf: fixture.output) == Data(fixture.brief.utf8))
        #expect(store.activity.filter { $0.name == "write_file" && $0.status == "verified" }.count == 1)
        // A new task cannot inherit the previous task's artifact links.
        store.draft = "Give a short conversational answer without using tools."
        try #require(store.send() != nil)
        await store.waitForConversationTaskToSettle()
        #expect(store.messages.last?.artifacts.isEmpty == true)
    }


    @Test func decliningAReplacementPreservesTheExistingBriefAndDisablesBlindContinue() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let existing = Data("Existing user brief. Never replace without review.".utf8)
        try existing.write(to: fixture.output)
        var turns = 0
        let store = AssistantStore(persistenceURL: nil, complete: { _, _, _ in
            turns += 1
            return .init(content: "", toolCalls: [turns == 1 ? fixture.read : fixture.write])
        })
        defer { store.stop() }
        store.grants = fixture.grants; store.draft = fixture.prompt
        try #require(store.send() != nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while store.pendingReview == nil, store.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(store.pendingReview?.call.name == "write_file")
        #expect(try Data(contentsOf: fixture.output) == existing)
        store.denyReview(); await store.waitForConversationTaskToSettle()
        #expect(store.phase == .needsInput && !store.canResumeCurrentTask)
        store.resume(); await store.waitForConversationTaskToSettle()
        #expect(turns == 2 && store.pendingReview == nil)
        #expect(try Data(contentsOf: fixture.output) == existing)
        #expect(!store.activity.contains { $0.name == "write_file" && $0.status == "verified" })
    }

    @Test func restartRestoresTheSavedBriefLinkWithoutInvokingAProviderOrReplayingWrites() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let state = fixture.root.appendingPathComponent("state/state.json")
        let history = AssistantConversationHistory(stateURL: state)
        var turns = 0
        let store = AssistantStore(persistenceURL: state, complete: { _, _, _ in
            turns += 1
            if turns == 1 { return .init(content: "", toolCalls: [fixture.read]) }
            if turns == 2 { return .init(content: "", toolCalls: [fixture.write]) }
            throw RelayError.message("Synthetic provider failure after save")
        }, conversationHistory: history)
        await store.waitForConversationTaskToSettle()
        store.grants = fixture.grants; store.draft = fixture.prompt
        try #require(store.send() != nil)
        await store.waitForConversationTaskToSettle()
        #expect(store.phase == .failed)
        let original = try Data(contentsOf: fixture.output)
        try await history.close()
        var providerCalls = 0
        let reopenedHistory = AssistantConversationHistory(stateURL: state)
        let reopened = AssistantStore(persistenceURL: state, complete: { _, _, _ in
            providerCalls += 1
            throw RelayError.message("Restoring history must not execute a task")
        }, conversationHistory: reopenedHistory)
        await reopened.waitForConversationTaskToSettle()
        let outputPath = try fixture.canonicalOutput
        #expect(reopened.messages.contains { $0.artifacts.contains(outputPath) })
        #expect(!reopened.isRunning && !reopened.canResumeCurrentTask)
        reopened.resume(); await reopened.waitForConversationTaskToSettle()
        #expect(providerCalls == 0)
        #expect(try Data(contentsOf: fixture.output) == original)
        try await reopenedHistory.close()
    }

}

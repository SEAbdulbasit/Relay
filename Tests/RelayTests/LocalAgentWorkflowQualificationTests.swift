import Foundation
import Testing
@testable import Relay

/// Explicit local-model qualification through Store's real prompt, execution,
/// journal and readback paths. The inference menu is restricted to two file
/// tools; returned paths are checked before Store can dispatch any proposal.
@MainActor struct LocalAgentWorkflowQualificationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_LOCAL_WORKFLOW_TEST_MODEL"] != nil), .timeLimit(.minutes(6)))
    func realLocalModelCreatesAndReadsAnExactGrantedFileWithoutCLI() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["RELAY_LOCAL_WORKFLOW_TEST_MODEL"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-local-workflow-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("receipt.txt")
        let expected = "Relay local workflow café 0042"
        let client = LocalModelClient()
        defer { client.unload() }
        var calls: [String] = []
        var generations = 0
        let store = AssistantStore(persistenceURL: nil, complete: { messages, definitions, configuration in
            generations += 1
            guard generations <= 6 else { throw RelayError.message("The bounded local workflow exceeded six planning turns.") }
            let bounded = definitions.filter { ["write_file", "read_file"].contains($0.name) }
            let reply = try await client.complete(messages: messages, tools: bounded, configuration: configuration)
            for call in reply.toolCalls {
                guard ["write_file", "read_file"].contains(call.name), call.arguments["path"]?.string == destination.path else {
                    throw RelayError.message("The local qualification rejected an action outside its exact synthetic file.")
                }
                calls.append(call.name)
            }
            return reply
        })
        defer { store.stop() }
        await store.waitForConversationTaskToSettle()
        store.configuration = ModelConfiguration(modelPath: path, computeBackend: "gpu", model: "Gemma 4 E4B")
        store.grants = [ScopeGrant(path: root.path, writable: true)]
        store.draft = "Create a new plain text file at exactly \(destination.path) containing exactly this text, without a trailing newline: \(expected)\nThen read that file back and report whether it contains the exact text. Use only write_file and read_file for this synthetic file; do not inspect or open apps."
        _ = try #require(store.send())
        let end = ContinuousClock.now.advanced(by: .seconds(240))
        while store.isRunning && store.pendingReview == nil {
            try #require(ContinuousClock.now < end, "The bounded local file workflow did not settle.")
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(store.pendingReview == nil, "An unexpected review stopped the synthetic new-file workflow.")
        await store.waitForConversationTaskToSettle()
        #expect(FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: destination) == Data(expected.utf8))
        #expect(calls.filter { $0 == "write_file" }.count == 1)
        #expect(calls.contains("read_file"))
        #expect(store.errorMessage == nil, Comment(rawValue: store.errorMessage ?? ""))
    }
}

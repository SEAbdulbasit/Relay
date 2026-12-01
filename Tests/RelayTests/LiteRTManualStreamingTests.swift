import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay

@MainActor @Suite struct LiteRTManualStreamingTests {
    private func chunk(text: String? = nil, calls: [[String: Any]] = [], channels: [String: String] = [:]) throws -> String {
        var object: [String: Any] = ["role": "assistant"]
        if let text { object["content"] = [["type": "text", "text": text]] }
        if !calls.isEmpty { object["tool_calls"] = calls }
        if !channels.isEmpty { object["channels"] = channels }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func call(_ id: String = "owned-stream-call", text: String = "Exact cafe\u{301} 🌍") -> [String: Any] {
        ["id": id, "type": "function", "function": ["name": "write_file", "arguments": ["path": "/owned/stream.txt", "content": text]]]
    }

    @Test func nativeChunkReducerExposesTextImmediatelyAndOnlyCompleteFinalProposals() throws {
        var stream = LiteRTLM.RelayManualToolStream()
        let firstChunk = try stream.receive(chunk(text: "Preparing "))
        let first = try #require(firstChunk)
        #expect(first.toolCalls.isEmpty && first.toString == "Preparing ")
        let mixedChunk = try stream.receive(chunk(text: "review.", calls: [call()], channels: ["analysis": "not final answer"]))
        let mixed = try #require(mixedChunk)
        #expect(mixed.toolCalls.isEmpty && mixed.toString == "review.")
        let finalChunk = try stream.finish()
        let result = try #require(finalChunk)
        #expect(result.contents.isEmpty && result.channels.isEmpty && result.toolCalls.count == 1)
        let proposal = try LocalModelClient.parseReply(result, availableTools: ["write_file"])
        #expect(proposal.toolCalls.first?.id == "owned-stream-call")
        #expect(proposal.toolCalls.first?.arguments["content"] == .string("Exact cafe\u{301} 🌍"))
        #expect(throws: (any Error).self) { try stream.finish() }
    }

    @Test func toolOnlyChunksWaitUntilFinalAndAnEmptyTextOnlyStreamHasNoInventedActions() throws {
        var tools = LiteRTLM.RelayManualToolStream()
        #expect(try tools.receive(chunk(calls: [call()])) == nil)
        #expect(try tools.finish()?.toolCalls.count == 1)
        var text = LiteRTLM.RelayManualToolStream()
        #expect(try text.receive(chunk(text: "A plain answer"))?.toolCalls.isEmpty == true)
        #expect(try text.finish() == nil)
    }

    @Test func duplicateOrIncompleteNativeCallsFailTheWholeFinalProposal() throws {
        var duplicate = LiteRTLM.RelayManualToolStream()
        _ = try duplicate.receive(chunk(calls: [call(), call()]))
        #expect(throws: (any Error).self) { try duplicate.finish() }
        var incomplete = LiteRTLM.RelayManualToolStream()
        _ = try incomplete.receive(chunk(calls: [call(), ["function": ["name": "write_file", "arguments": "partial JSON"]]]))
        #expect(throws: (any Error).self) { try incomplete.finish() }
    }

    @Test func nativeOpaqueIDsAndArgumentsPreserveExactUnicodeBytes() throws {
        var stream = LiteRTLM.RelayManualToolStream()
        let ids = ["caf\u{e9}", "cafe\u{301}"]
        _ = try stream.receive(chunk(calls: ids.map { call($0) }))
        let finalChunk = try stream.finish()
        let result = try #require(finalChunk)
        #expect(result.toolCalls.map { Data($0.id.utf8) } == ids.map { Data($0.utf8) })
    }

    @Test func prefinalNativeJSONBytesCallCountsAndChunkCountsAreBoundedWithoutPartialProposals() throws {
        var oversized = LiteRTLM.RelayManualToolStream()
        _ = try oversized.receive(chunk(calls: [call()]))
        #expect(throws: (any Error).self) {
            try oversized.receive(chunk(text: String(repeating: "x", count: LiteRTLM.RelayManualToolStream.maximumJSONBytes)))
        }
        #expect(throws: (any Error).self) { try oversized.finish() }

        var excessiveCalls = LiteRTLM.RelayManualToolStream()
        _ = try excessiveCalls.receive(chunk(calls: [call()]))
        #expect(throws: (any Error).self) {
            try excessiveCalls.receive(chunk(calls: (0..<8).map { call("second-\($0)") }))
        }
        #expect(throws: (any Error).self) { try excessiveCalls.finish() }

        var excessiveChunks = LiteRTLM.RelayManualToolStream()
        for _ in 0..<LiteRTLM.RelayManualToolStream.maximumChunks { _ = try excessiveChunks.receive("{}") }
        #expect(throws: (any Error).self) { try excessiveChunks.receive("{}") }
        #expect(throws: (any Error).self) { try excessiveChunks.finish() }
    }

    @Test func manualRoleCannotBeChangedAndSlowDeliveryNeverSilentlyDropsAProposal() throws {
        var invalid = LiteRTLM.RelayManualToolStream()
        _ = try invalid.receive(chunk(calls: [call()]))
        #expect(throws: (any Error).self) {
            try invalid.receive(#"{"role":"user","tool_calls":[{"function":{"name":"write_file","arguments":{}}}]}"#)
        }
        #expect(throws: (any Error).self) { try invalid.finish() }
        var continuation: AsyncThrowingStream<LiteRTLM.Message, Error>.Continuation?
        let bounded = AsyncThrowingStream<LiteRTLM.Message, Error>(bufferingPolicy: .bufferingOldest(1)) { continuation = $0 }
        let output = try #require(continuation)
        try LiteRTLM.RelayManualToolStream.yield(LiteRTLM.Message("First", role: .model), to: output)
        #expect(throws: (any Error).self) {
            try LiteRTLM.RelayManualToolStream.yield(LiteRTLM.Message("Second", role: .model), to: output)
        }
        output.finish()
        _ = bounded
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_GEMMA_MODEL_PATH"] != nil), .timeLimit(.minutes(10)))
    func realNativeCallbackReturnsSchemaOnlyRequestsWithAutomaticCallingDisabled() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["RELAY_GEMMA_MODEL_PATH"])
        let engine = LiteRTLM.Engine(engineConfig: try .init(modelPath: path, backend: .cpu(),
            maxNumTokens: 2_048, cacheDir: FileManager.default.temporaryDirectory.path))
        try await engine.initialize()
        let tools = try LiteRTLM.RelayNativeTools.makeTools(named: ["capability_probe"])
        let conversation = try await engine.createConversation(with: .init(
            systemMessage: LiteRTLM.Message("Call capability_probe exactly once with marker relay-ready. This test returns only a tool proposal; do not answer in prose."),
            tools: tools, automaticToolCalling: false))
        var calls: [LiteRTLM.ToolCall] = []
        for try await message in conversation.sendMessageStream(LiteRTLM.Message("Request capability_probe with marker relay-ready now."),
            maxOutputTokens: 256, thinkingConfig: .init(enableThinking: false)) {
            calls += message.toolCalls
        }
        #expect(calls.count == 1 && calls.first?.name == "capability_probe")
        #expect(calls.first?.arguments["marker"] as? String == "relay-ready")
        // Every Relay schema run() throws. A callback that accidentally dispatches
        // the tool would recurse and fail to return this original proposal.
    }
}

import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay

@MainActor struct LocalModelFinalChannelTests {
    @Test func finalOnlyReplyPreservesExactTextWithoutExposingReasoning() throws {
        let expected = "Final cafe\u{301} 🌍"
        let reply = try LocalModelClient.parseReply(LiteRTLM.Message(contents: [], role: .model,
            channels: ["final": expected, "analysis": "Private reasoning must remain hidden."]), availableTools: [])
        #expect(Data(reply.content.utf8) == Data(expected.utf8))
        #expect(reply.toolCalls.isEmpty)
    }

    @Test func reasoningOnlyReplyRemainsEmptyAndCannotLeakThroughFallback() {
        #expect(throws: (any Error).self) {
            try LocalModelClient.parseReply(LiteRTLM.Message(contents: [], role: .model,
                channels: ["analysis": "Private", "thought": "Private"]), availableTools: [])
        }
    }

    @Test func ordinaryContentIsPreferredWithoutConcatenatingChannels() throws {
        let reply = try LocalModelClient.parseReply(LiteRTLM.Message("Visible answer", role: .model,
            channels: ["final": "Another representation", "analysis": "Private"]), availableTools: [])
        #expect(reply.content == "Visible answer")
    }
}

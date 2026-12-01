import Foundation
import Testing
@preconcurrency import LiteRTLM
@testable import Relay

@MainActor struct NativeRuntimeConfigurationTests {
    @Test func suspendedEngineSetupKeepsItsFlagsUntilItSettles() async throws {
        var release: CheckedContinuation<Void, Never>?
        var firstEntered = false, secondRequested = false, secondEntered = false
        let first = Task {
            try await NativeLocalModelRuntime.withConfiguration(backend: "cpu", enableSpeculativeDecoding: true,
                                                                 visionTokenBudget: 280) {
                firstEntered = true
                await withCheckedContinuation { release = $0 }
                #expect(LiteRTLM.ExperimentalFlags.enableSpeculativeDecoding == true)
                #expect(LiteRTLM.ExperimentalFlags.gpuEnableMetalResidencySet == false)
                #expect(LiteRTLM.ExperimentalFlags.visualTokenBudget == 280)
            }
        }
        defer { release?.resume(); first.cancel() }
        try await awaitLMStudioCondition { firstEntered }
        let second = Task {
            secondRequested = true
            try await NativeLocalModelRuntime.withConfiguration(backend: "gpu", enableSpeculativeDecoding: false) {
                secondEntered = true
                #expect(LiteRTLM.ExperimentalFlags.gpuEnableMetalResidencySet == true)
                #expect(LiteRTLM.ExperimentalFlags.enableSpeculativeDecoding == false)
            }
        }
        try await awaitLMStudioCondition { secondRequested }
        #expect(!secondEntered)
        release?.resume(); release = nil
        try await first.value
        try await second.value
        #expect(secondEntered)
    }

    @Test func aCancelledQueuedSetupNeverChangesTheActiveEngineFlags() async throws {
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            try await NativeLocalModelRuntime.withConfiguration(backend: "cpu", enableSpeculativeDecoding: false,
                                                                 visionTokenBudget: 140) {
                await withCheckedContinuation { release = $0 }
                #expect(LiteRTLM.ExperimentalFlags.visualTokenBudget == 140)
            }
        }
        defer { release?.resume(); first.cancel() }
        try await awaitLMStudioCondition { release != nil }
        var requested = false, entered = false
        let queued = Task {
            requested = true
            try await NativeLocalModelRuntime.withConfiguration(backend: "gpu", enableSpeculativeDecoding: true) { entered = true }
        }
        try await awaitLMStudioCondition { requested }
        queued.cancel()
        release?.resume(); release = nil
        try await first.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(!entered)
    }

    @Test func conversationsPinTheirBudgetAndKeepManualToolCallingAndOtherSettings() throws {
        let sampler = try LiteRTLM.SamplerConfig(topK: 64, topP: 0.95, temperature: 0.15)
        let original = LiteRTLM.ConversationConfig(systemMessage: .init("Synthetic policy", role: .system),
            initialMessages: [.init("Synthetic history")], samplerConfig: sampler, loraPath: "/SYNTHETIC/text",
            audioLoraPath: "/SYNTHETIC/audio", enableToolCallStreaming: false,
            thinkingConfig: .init(enableThinking: false), automaticToolCalling: false,
            enableResponseFormat: true, visualTokenBudget: 560, chatTemplate: "Synthetic template")
        let config = NativeLocalModelRuntime.conversationConfiguration(original, visionTokenBudget: 280,
                                                                        speculativeDecodingActive: false)
        #expect(config.visualTokenBudget == 280)
        #expect(config.enableSpeculativeDecoding == false)
        #expect(!config.automaticToolCalling && !config.enableToolCallStreaming)
        #expect(config.systemMessage?.toString == original.systemMessage?.toString)
        #expect(config.initialMessages.count == 1 && config.tools.isEmpty)
        #expect(config.loraPath == original.loraPath && config.audioLoraPath == original.audioLoraPath)
        #expect(config.samplerConfig?.topK == sampler.topK && config.enableResponseFormat)
        #expect(config.thinkingConfig?.enableThinking == false && config.chatTemplate == original.chatTemplate)
        let defaulted = NativeLocalModelRuntime.conversationConfiguration(.init(automaticToolCalling: false),
            visionTokenBudget: 560, speculativeDecodingActive: true)
        #expect(defaulted.visualTokenBudget == 560 && defaulted.enableSpeculativeDecoding == true)
    }
}

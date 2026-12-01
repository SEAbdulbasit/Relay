import Foundation
@preconcurrency import LiteRTLM

/// MainActor seams keep ownership in LocalModelClient; tests substitute an in-memory
/// session without loading weights or dispatching computer actions.
@MainActor protocol LocalModelRuntime: AnyObject {
    func createConversation(config: LiteRTLM.ConversationConfig) async throws -> any LocalConversationSession
}

@MainActor protocol LocalConversationSession: AnyObject, Sendable {
    func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message
    nonisolated func cancel()
}

@MainActor final class NativeLocalModelRuntime: LocalModelRuntime {
    // LiteRT-LM reads process-wide experimental flags while initializing an
    // engine and creating a conversation. These short setup operations must
    // settle before another runtime changes them; generation itself is independent.
    private static let configurationLease = LocalInferenceLease()
    private let engine: LiteRTLM.Engine
    private let backend: String
    private let visionTokenBudget: Int32
    let speculativeDecodingActive: Bool
    private init(engine: LiteRTLM.Engine, backend: String, visionTokenBudget: Int32, speculativeDecodingActive: Bool) {
        self.engine = engine
        self.backend = backend
        self.visionTokenBudget = visionTokenBudget
        self.speculativeDecodingActive = speculativeDecodingActive
    }

    static func withConfiguration<Value>(backend: String, enableSpeculativeDecoding: Bool,
                                         visionTokenBudget: Int32 = 560,
                                         operation: () async throws -> Value) async throws -> Value {
        try await configurationLease.withLease {
            configureExperimentalFlags(backend: backend, enableSpeculativeDecoding: enableSpeculativeDecoding,
                                       visionTokenBudget: visionTokenBudget)
            return try await operation()
        }
    }

    private static func configureExperimentalFlags(backend: String, enableSpeculativeDecoding: Bool, visionTokenBudget: Int32 = 560) {
        LiteRTLM.ExperimentalFlags.optIntoExperimentalAPIs()
        LiteRTLM.ExperimentalFlags.gpuEnableMetalResidencySet = (backend == "gpu")
        LiteRTLM.ExperimentalFlags.filterChannelContentFromKvCache = true
        LiteRTLM.ExperimentalFlags.visualTokenBudget = visionTokenBudget
        LiteRTLM.ExperimentalFlags.enableSpeculativeDecoding = enableSpeculativeDecoding
    }

    static func engineConfiguration(url: URL, backend: String, cache: URL, vision: Bool = false) throws -> LiteRTLM.EngineConfig {
        guard ["cpu", "gpu"].contains(backend) else { throw RelayError.message("Choose CPU or GPU for local inference.") }
        // Keep the engine's CPU default. GPU uses float32 activations to mitigate a
        // reported lower-precision long-context copying failure; qualification is still required.
        return try LiteRTLM.EngineConfig(modelPath: url.path, backend: backend == "gpu" ? .gpu : .cpu(),
            visionBackend: vision ? .cpu() : nil,
            maxNumTokens: LocalModelClient.maximumNativeTokens, cacheDir: cache.path,
            activationDataType: backend == "gpu" ? .float32 : nil)
    }

    static func load(url: URL, backend: String, cache: URL, vision: Bool = false) async throws -> any LocalModelRuntime {
        let config = try engineConfiguration(url: url, backend: backend, cache: cache, vision: vision)
        // LiteRT-LM 0.18.1 can crash while destroying the GPU MTP drafter.
        // Keep GPU inference available without speculative decoding.
        let useSpeculativeDecoding = backend == "cpu" && !vision
        let visionBudget: Int32
        if vision {
            let info = try LiteRTLM.ModelInfo(throwingModelPath: url.path)
            guard info.inputModalities.vision else { throw RelayError.message("This model package does not accept image input.") }
            let supported = info.visionSignatureSelection()?.filter { (1...560).contains($0) } ?? []
            let advertised = info.maxVisionTokenBudget()
            visionBudget = Int32(supported.max() ?? (advertised > 0 ? min(280, advertised) : 280))
        } else { visionBudget = 560 }
        do {
            return try await withConfiguration(backend: backend, enableSpeculativeDecoding: useSpeculativeDecoding,
                                                visionTokenBudget: visionBudget) {
                let engine = LiteRTLM.Engine(engineConfig: config)
                try await engine.initialize()
                try Task.checkCancellation()
                return NativeLocalModelRuntime(engine: engine, backend: backend, visionTokenBudget: visionBudget,
                                               speculativeDecodingActive: useSpeculativeDecoding)
            }
        } catch {
            try Task.checkCancellation()
            guard useSpeculativeDecoding else { throw error }
            // Fall back cleanly if the selected .litertlm package does not bundle MTP draft heads.
            return try await withConfiguration(backend: backend, enableSpeculativeDecoding: false,
                                                visionTokenBudget: visionBudget) {
                let fallbackEngine = LiteRTLM.Engine(engineConfig: config)
                try await fallbackEngine.initialize()
                try Task.checkCancellation()
                return NativeLocalModelRuntime(engine: fallbackEngine, backend: backend, visionTokenBudget: visionBudget,
                                               speculativeDecodingActive: false)
            }
        }
    }

    func createConversation(config: LiteRTLM.ConversationConfig) async throws -> any LocalConversationSession {
        try await Self.withConfiguration(backend: backend, enableSpeculativeDecoding: speculativeDecodingActive,
                                         visionTokenBudget: visionTokenBudget) {
            let bounded = Self.conversationConfiguration(config, visionTokenBudget: visionTokenBudget,
                                                         speculativeDecodingActive: speculativeDecodingActive)
            let conversation = try await engine.createConversation(with: bounded)
            return NativeLocalConversationSession(conversation: conversation)
        }
    }

    /// Capture every setting used by sendMessage in the conversation. In
    /// particular a nonnil visual budget prevents an SDK read of global flags
    /// while another independent engine is being configured.
    static func conversationConfiguration(_ config: LiteRTLM.ConversationConfig, visionTokenBudget: Int32,
                                           speculativeDecodingActive: Bool) -> LiteRTLM.ConversationConfig {
        LiteRTLM.ConversationConfig(systemMessage: config.systemMessage, initialMessages: config.initialMessages,
            tools: config.tools, samplerConfig: config.samplerConfig, loraPath: config.loraPath,
            audioLoraPath: config.audioLoraPath, enableToolCallStreaming: config.enableToolCallStreaming,
            thinkingConfig: config.thinkingConfig, automaticToolCalling: config.automaticToolCalling,
            enableResponseFormat: config.enableResponseFormat,
            visualTokenBudget: min(config.visualTokenBudget ?? visionTokenBudget, visionTokenBudget),
            enableSpeculativeDecoding: config.enableSpeculativeDecoding ?? speculativeDecodingActive,
            chatTemplate: config.chatTemplate)
    }
}

@MainActor private final class NativeLocalConversationSession: LocalConversationSession {
    private nonisolated let conversation: LiteRTLM.Conversation
    init(conversation: LiteRTLM.Conversation) { self.conversation = conversation }
    func send(_ message: LiteRTLM.Message) async throws -> LiteRTLM.Message {
        // Manual streaming has a local SDK fix and bounded reduction tests, but
        // native callback teardown/draining still needs qualification before it
        // can own the shared production inference lease. Keep the settled API.
        try await conversation.sendMessage(message, maxOutputTokens: LocalModelClient.maximumOutputTokens,
            thinkingConfig: LiteRTLM.ThinkingConfig(enableThinking: false))
    }
    nonisolated func cancel() { try? conversation.cancel() }
}

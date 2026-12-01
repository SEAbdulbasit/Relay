import Foundation

/// Conservative admission to a single-turn specialist, not an executor. Returned
/// calls still pass through the ordinary Store validation, scope and review loop.
nonisolated enum FastActionModelPolicy {
    // FunctionGemma's tool-use preamble. The provider renders the actual schema.
    static let toolCallingPreamble = "You are a model that can do function calling with the following functions."

    static func tools(messages: [ModelMessage], available: [ToolDefinition]) -> [ToolDefinition]? {
        let conversation = messages.filter { $0.role != "system" }
        guard conversation.count == 1, let request = conversation.first, request.role == "user",
              request.toolCalls.isEmpty, request.content.utf8.count <= 512 else { return nil }
        let text = request.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty, !text.contains("\n"), !text.contains(";"), !text.contains("&&"),
              ![" then ", " after ", " and ", " before ", " followed by "].contains(where: text.contains) else { return nil }
        let names: Set<String>
        if text.hasPrefix("open ") || text.hasPrefix("launch ") {
            // URL navigation has its own destination review and stays with the planner.
            guard !text.contains("://"), !text.contains("www."), !text.contains("/") else { return nil }
            names = ["list_apps", "open_app"]
        } else if text.hasPrefix("find ") || text.hasPrefix("search ") || text.hasPrefix("look for ") {
            guard text.contains("file") || text.contains("document") || text.contains("folder") else { return nil }
            names = ["search_files", "list_files"]
        } else if text.hasPrefix("list ") && (text.contains("app") || text.contains("application")) {
            names = ["list_apps"]
        } else if text.hasPrefix("calculate ") || text.hasPrefix("what is ") {
            guard text.rangeOfCharacter(from: .decimalDigits) != nil else { return nil }
            let prefix = text.hasPrefix("calculate ") ? "calculate " : "what is "
            let expression = text.dropFirst(prefix.count)
            let allowed = CharacterSet(charactersIn: "0123456789+-*/×÷^().,%? \t")
            guard expression.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
            names = ["calculate"]
        } else { return nil }
        let result = available.filter { names.contains($0.name) }
        return result.isEmpty ? nil : result
    }

    static func accepts(_ reply: ModelReply, tools: [ToolDefinition]) -> Bool {
        reply.toolCalls.count == 1 && tools.contains { $0.name == reply.toolCalls[0].name }
            && reply.content.utf8.count <= 2_048
    }
}

@MainActor final class FastActionModelRouter {
    typealias Completion = @MainActor ([ModelMessage], [ToolDefinition], ModelConfiguration) async throws -> ModelReply
    let preferences: ActionModelPreferences
    private let embedded: LocalModelClient
    private let server: LMStudioClient
    private let completionOverride: Completion?
    private var generation: UInt64 = 0
    private(set) var lastRoute: String?

    struct IndependentSelection: Sendable {
        let configuration: ModelConfiguration
        let validate: @MainActor @Sendable () throws -> Void
    }

    init(preferences: ActionModelPreferences, embedded: LocalModelClient = LocalModelClient(), server: LMStudioClient = LMStudioClient(), complete: Completion? = nil) {
        self.preferences = preferences; self.embedded = embedded; self.server = server
        completionOverride = complete
    }

    func invalidate() {
        if generation < .max { generation += 1 }
        lastRoute = nil
        embedded.invalidateConversation(); server.invalidate()
    }
    func unload() { invalidate(); embedded.unload() }
    func drain() async { await server.drain() }

    func clearRoute() { lastRoute = nil }

    func independentSelection(primary: ModelConfiguration) -> IndependentSelection? {
        guard let selected = preferences.readyModel, !selected.isSameActionModel(as: primary),
              [.liteRTLM, .lmStudio].contains(selected.backend) else { return nil }
        let expectedGeneration = generation, revision = preferences.revision
        return IndependentSelection(configuration: selected, validate: { [weak self] in
            try Task.checkCancellation()
            guard let self, self.generation == expectedGeneration, self.generation < .max,
                  self.preferences.revision == revision, self.preferences.readyModel == selected else {
                throw CancellationError()
            }
        })
    }

    /// The app has already classified this lane as an independent bounded read.
    /// It never dispatches a tool or falls back on its own; the paired coordinator
    /// publishes both complete, validated proposals together or neither.
    func proposeIndependent(messages: [ModelMessage], tools: [ToolDefinition], selection: IndependentSelection,
                            authorize: @escaping @MainActor @Sendable () async throws -> Void) async throws -> ModelReply {
        try selection.validate()
        guard !tools.isEmpty, tools.count <= 2,
              messages.reduce(0, { $0 + $1.content.utf8.count }) <= 12_000 else {
            throw RelayError.message("The independent action proposal exceeds its local budget.")
        }
        do {
            try await authorize()
            let reply = try await complete(messages: messages, tools: tools, configuration: selection.configuration,
                                           authorize: authorize)
            try selection.validate()
            try await authorize()
            guard FastActionModelPolicy.accepts(reply, tools: tools) else {
                throw RelayError.message("The independent action model did not return one supplied tool.")
            }
            try ToolPolicy.validate(reply.toolCalls[0], against: tools)
            return reply
        } catch {
            try selection.validate()
            try await authorize()
            throw error
        }
    }

    func recordIndependentRoute(configuration: ModelConfiguration) {
        lastRoute = "Parallel planning: workspace + \(configuration.localModelDisplayName)"
    }

    func check() async throws {
        let expectedGeneration = generation
        let (id, configuration) = try preferences.beginCheck()
        do {
            let tools = MacTools.definitions.filter { $0.name == "list_apps" }
            let reply = try await complete(messages: [
                ModelMessage(role: "system", content: FastActionModelPolicy.toolCallingPreamble + " Return one list_apps tool call with no arguments. This is a synthetic capability check; no tool will be executed."),
                ModelMessage(role: "user", content: "List installed apps.")
            ], tools: tools, configuration: configuration, authorize: nil)
            guard FastActionModelPolicy.accepts(reply, tools: tools), reply.toolCalls[0].arguments.isEmpty else {
                throw RelayError.message("The selected model did not return the expected structured call.")
            }
            try Task.checkCancellation()
            guard generation == expectedGeneration, generation < .max else { throw CancellationError() }
            preferences.finishCheck(id, model: configuration, error: nil)
        } catch {
            preferences.finishCheck(id, model: configuration, error: error)
            embedded.unload()
            throw error
        }
    }

    func propose(messages: [ModelMessage], tools: [ToolDefinition], primary: ModelConfiguration,
                 authorize: (@MainActor @Sendable () async throws -> Void)?) async throws -> ModelReply? {
        lastRoute = nil
        if !preferences.enabled { unload(); return nil }
        let expectedGeneration = generation
        guard let selected = preferences.readyModel, !selected.isSameActionModel(as: primary),
              let subset = FastActionModelPolicy.tools(messages: messages, available: tools) else { return nil }
        let revision = preferences.revision
        // Preserve the original scope and policy instructions as well as the
        // request. If they exceed a small specialist's budget, use the planner.
        guard messages.reduce(0, { $0 + $1.content.utf8.count }) <= 12_000 else { return nil }
        let input = [ModelMessage(role: "system", content: FastActionModelPolicy.toolCallingPreamble + " Choose exactly one of the supplied tools for the user's request. Preserve exact names, paths, numbers and all scope constraints in the following instructions. Return no call if the request needs dependent steps or more context. Tool execution and verification belong to Relay.")] + messages
        do {
            try await authorize?()
            let reply = try await complete(messages: input, tools: subset, configuration: selected, authorize: authorize)
            try Task.checkCancellation(); try await authorize?()
            guard revision == preferences.revision, preferences.readyModel == selected,
                  generation == expectedGeneration, generation < .max else { throw CancellationError() }
            guard FastActionModelPolicy.accepts(reply, tools: subset) else { return nil }
            try ToolPolicy.validate(reply.toolCalls[0], against: subset)
            lastRoute = "Local action model: \(selected.localModelDisplayName)"
            return reply
        } catch {
            try Task.checkCancellation(); try await authorize?()
            guard revision == preferences.revision, generation == expectedGeneration, generation < .max else { throw CancellationError() }
            // No tool has executed. The already selected workspace planner can
            // handle the original request under its existing source authorization.
            lastRoute = "The local specialist deferred to the workspace model."
            return nil
        }
    }

    private func complete(messages: [ModelMessage], tools: [ToolDefinition], configuration: ModelConfiguration,
                          authorize: (@MainActor @Sendable () async throws -> Void)?) async throws -> ModelReply {
        if let completionOverride {
            try await authorize?()
            let result = try await completionOverride(messages, tools, configuration)
            try await authorize?()
            return result
        }
        switch configuration.backend {
        case .liteRTLM:
            return try await embedded.complete(messages: messages, tools: tools, configuration: configuration, sourceAuthorization: authorize)
        case .lmStudio:
            guard let selection = configuration.lmStudio?.selection else { throw LMStudioFailure.invalidModel }
            return try await server.complete(messages: messages, tools: tools, selection: selection, sourceAuthorization: authorize)
        default: throw RelayError.message("Action specialists must run locally.")
        }
    }
}

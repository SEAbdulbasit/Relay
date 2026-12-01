// Relay-owned manual streaming boundary; not an upstream LiteRT-LM source file.
import Foundation

/// Reduces native JSON chunks without invoking ToolManager or any tool.run().
/// Text/channel deltas can be displayed immediately; complete tool requests are
/// returned only when native generation finishes and remain proposals for Relay.
public struct RelayManualToolStream {
    public static let maximumJSONBytes = 128 * 1_024
    public static let maximumChunks = 8_192
    public static let maximumPendingCalls = 8
    private var pendingCalls: [[String: Any]] = []
    private var receivedBytes = 0
    private var receivedChunks = 0
    private var finished = false
    public init() {}

    public mutating func receive(_ responseString: String) throws -> Message? {
        do {
            guard !finished, receivedChunks < Self.maximumChunks,
                  responseString.utf8.count <= Self.maximumJSONBytes - receivedBytes,
                  let data = responseString.data(using: .utf8),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LiteRTLMError.conversation(.invalidJson("Invalid or oversized manual stream chunk"))
            }
            receivedBytes += data.count; receivedChunks += 1
            if let role = object["role"], (role as? String) != "assistant" {
                throw LiteRTLMError.conversation(.invalidJson("Unexpected manual stream role"))
            }
            if let value = object["tool_calls"] {
                guard let calls = value as? [[String: Any]], calls.count <= Self.maximumPendingCalls - pendingCalls.count else {
                    throw LiteRTLMError.conversation(.invalidJson("Invalid or excessive manual stream tool calls"))
                }
                pendingCalls.append(contentsOf: calls)
            }
            guard object["content"] != nil || object["channels"] != nil else { return nil }
            let message = try Conversation.jsonToMessage(responseString)
            guard !message.contents.isEmpty || !message.channels.isEmpty else { return nil }
            return Message(contents: message.contents, role: message.role, channels: message.channels, toolCalls: [])
        } catch {
            // A rejected later chunk cannot leave an earlier partial tool
            // proposal available to a caller that catches the decoding error.
            pendingCalls.removeAll(); finished = true
            throw error
        }
    }

    public mutating func finish() throws -> Message? {
        guard !finished else { throw LiteRTLMError.conversation(.invalidJson("Manual stream already finished")) }
        finished = true
        guard !pendingCalls.isEmpty else { return nil }
        var ids = Set<Data>()
        for call in pendingCalls {
            guard let function = call["function"] as? [String: Any],
                  let name = function["name"] as? String, !name.isEmpty,
                  function["arguments"] is [String: Any] else {
                throw LiteRTLMError.conversation(.invalidJson("Incomplete manual stream tool request"))
            }
            if let id = call["id"] as? String, !id.isEmpty, !ids.insert(Data(id.utf8)).inserted {
                throw LiteRTLMError.conversation(.invalidJson("Duplicate manual stream tool request identity"))
            }
        }
        let data = try JSONSerialization.data(withJSONObject: ["role": "assistant", "tool_calls": pendingCalls])
        guard let text = String(data: data, encoding: .utf8) else {
            throw LiteRTLMError.conversation(.invalidJson("Invalid manual stream tool requests"))
        }
        return try Conversation.jsonToMessage(text)
    }

    /// An overrun is a failed whole stream, never a silently dropped delta or
    /// tool proposal. The callback retains native context until its final event.
    public static func yield(_ message: Message, to continuation: AsyncThrowingStream<Message, Error>.Continuation) throws {
        switch continuation.yield(message) {
        case .enqueued: return
        case .dropped: throw LiteRTLMError.conversation(.invalidResponse("Manual stream consumer exceeded its bounded buffer"))
        case .terminated: throw CancellationError()
        @unknown default: throw LiteRTLMError.conversation(.invalidResponse("Unknown manual stream delivery state"))
        }
    }
}

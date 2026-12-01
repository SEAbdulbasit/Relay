import Darwin
import Foundation

/// A trusted split of one fresh user request into exactly two independent,
/// read-only tool proposals. Neither classification nor proposal calls a tool.
/// The ordinary executor still owns scope, receipts, errors and goal completion.
nonisolated struct IndependentActionPlan: Sendable {
    struct Lane: Sendable {
        let objective: String
        let expectedCall: ToolCall
        let tools: [ToolDefinition]

        func messages(system: ModelMessage) -> [ModelMessage] {
            guard system.role == "system", system.toolCalls.isEmpty,
                  system.toolCallID == nil, system.toolName == nil else { return [] }
            var policy = system
            policy.content += "\nPropose exactly one supplied tool call for this independent request only. Preserve exact paths, query text and arithmetic. Relay executes and checks results; do not claim execution."
            return [policy, .init(role: "user", content: objective)]
        }
    }

    let originalObjective: String
    let synthesisTail: String?
    let lanes: [Lane]

    enum Failure: Error, LocalizedError {
        case invalidReplies
        var errorDescription: String? { "The independent proposals did not preserve their exact requested actions. No proposal was dispatched." }
    }
    private enum Kind: Equatable { case calculate, readFile, searchFiles, listFiles, listApps }
    private struct Request {
        let kind: Kind
        let objective: String
        let name: String
        let arguments: [String: JSONValue]
        let resource: String
    }
    private struct Tail {
        let text: String
        let kinds: Set<String>
    }
    private static let tails: [Tail] = [
        .init(text: "then add the results", kinds: ["calculate"]),
        .init(text: "then add both results", kinds: ["calculate"]),
        .init(text: "then sum the results", kinds: ["calculate"]),
        .init(text: "then compare them", kinds: ["calculate", "read_file"]),
        .init(text: "then compare the results", kinds: ["calculate"]),
        .init(text: "then compare the two files", kinds: ["read_file"]),
        .init(text: "then summarize them", kinds: ["read_file"]),
        .init(text: "then summarize both files", kinds: ["read_file"])
    ]

    /// Only the sole actual user message supplies clauses. System instructions,
    /// earlier assistant/tool messages and model-written split plans cannot do so.
    @MainActor static func make(messages: [ModelMessage], available: [ToolDefinition], grants: [ScopeGrant]) -> Self? {
        let userMessages = messages.filter { $0.role != "system" }
        guard userMessages.count == 1, let user = userMessages.first, user.role == "user",
              user.toolCalls.isEmpty, user.toolCallID == nil, user.toolName == nil,
              user.content.utf8.count <= 2_048, !user.content.contains("\0"),
              messages.allSatisfy({ $0.toolCalls.isEmpty && $0.toolCallID == nil && $0.toolName == nil }),
              messages.reduce(0, { $0 + $1.content.utf8.count }) <= 12_000,
              Set(available.map(\.name)).count == available.count else { return nil }

        var text = stripIntroduction(user.content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var tail: Tail?
        let tailCandidate = trimSentence(text)
        for candidate in tails {
            for separator in [", ", " "] {
                let suffix = separator + candidate.text
                if tailCandidate.lowercased().hasSuffix(suffix) {
                    text = String(tailCandidate.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    tail = candidate
                    break
                }
            }
            if tail != nil { break }
        }
        let lowered = " " + text.lowercased() + " "
        let dependent = [" then ", " after ", " before ", " using ", " based on ", " followed by ", " depending on ",
            " if ", " once ", " first ", " next ", " the result", " its ", " it ", " them ", " that ",
            " but ", " except ", " without ", " do not ", " don't ", " never ", " only ", " unless ", " instead "]
        guard !dependent.contains(where: lowered.contains), !text.contains(";"), !text.contains("&&"),
              let clauses = split(text), clauses.count == 2,
              let first = request(clauses[0], inheriting: nil, grants: grants),
              let second = request(clauses[1], inheriting: first.kind, grants: grants),
              first.resource != second.resource else { return nil }
        if let tail {
            guard first.name == second.name, tail.kinds.contains(first.name) else { return nil }
        }
        let token = UUID().uuidString.lowercased()
        var lanes: [Lane] = []
        for (index, request) in [first, second].enumerated() {
            let subset = available.filter { $0.name == request.name }
            guard subset.count == 1 else { return nil }
            let expected = ToolCall(id: "parallel-\(token)-\(index)", name: request.name, arguments: request.arguments)
            guard (try? ToolPolicy.validate(expected, against: subset)) != nil else { return nil }
            lanes.append(.init(objective: request.objective, expectedCall: expected, tools: subset))
        }
        return Self(originalObjective: user.content, synthesisTail: tail?.text, lanes: lanes)
    }

    /// Both models must propose exactly the independently expected calls. IDs
    /// are reissued by the app in source order, so colliding provider IDs cannot
    /// merge tool receipts. Model narration is discarded before any dispatch.
    @MainActor func validatedReply(_ replies: [ModelReply]) throws -> ModelReply {
        guard lanes.count == 2, replies.count == lanes.count else { throw Failure.invalidReplies }
        var combined: [ToolCall] = []
        for (lane, reply) in zip(lanes, replies) {
            guard reply.content.utf8.count <= 2_048, reply.toolCalls.count == 1, let call = reply.toolCalls.first,
                  !call.id.isEmpty, call.id.utf8.count <= 256,
                  !call.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  Self.bytesEqual(call.name, lane.expectedCall.name), call.arguments.count == lane.expectedCall.arguments.count else { throw Failure.invalidReplies }
            try ToolPolicy.validate(call, against: lane.tools)
            for (key, expected) in lane.expectedCall.arguments {
                guard let actual = call.arguments[key] else { throw Failure.invalidReplies }
                if call.name == "calculate", key == "expression", let left = actual.string, let right = expected.string {
                    guard Self.canonicalArithmetic(left) == Self.canonicalArithmetic(right) else { throw Failure.invalidReplies }
                } else {
                    guard Self.exactJSON(actual, expected) else { throw Failure.invalidReplies }
                }
            }
            combined.append(lane.expectedCall)
        }
        guard Set(combined.map(\.id)).count == combined.count else { throw Failure.invalidReplies }
        return .init(content: "", toolCalls: combined)
    }

    private static func request(_ raw: String, inheriting: Kind?, grants: [ScopeGrant]) -> Request? {
        let text = stripIntroduction(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        for prefix in ["calculate ", "what is "] where lower.hasPrefix(prefix) {
            return arithmetic(String(text.dropFirst(prefix.count)))
        }
        if ["list apps", "list installed apps", "list applications", "list installed applications"].contains(trimSentence(lower)) {
            return .init(kind: .listApps, objective: text, name: "list_apps", arguments: [:], resource: "list_apps")
        }
        for prefix in ["list files in folder ", "list files in ", "list the files in "] where lower.hasPrefix(prefix) {
            return scopedPath(String(text.dropFirst(prefix.count)), listing: true, grants: grants)
        }
        for prefix in ["read both ", "read the file ", "read file ", "read "] where lower.hasPrefix(prefix) {
            return scopedPath(String(text.dropFirst(prefix.count)), listing: false, grants: grants)
        }
        for prefix in ["find files named ", "find file named ", "find the file named ", "search for files named ", "search for file named ",
            "search files for ", "search filenames for "] where lower.hasPrefix(prefix) {
            return search(String(text.dropFirst(prefix.count)), grants: grants)
        }
        switch inheriting {
        case .some(.calculate): return arithmetic(text)
        case .some(.readFile): return scopedPath(text, listing: false, grants: grants)
        case .some(.searchFiles):
            for prefix in ["files named ", "file named "] where lower.hasPrefix(prefix) {
                return search(String(text.dropFirst(prefix.count)), grants: grants)
            }
            return search(text, grants: grants)
        default: return nil
        }
    }

    private static func arithmetic(_ raw: String) -> Request? {
        let expression = trimSentence(raw)
        guard expression.utf8.count <= 256, (try? LocalArithmetic.evaluate(expression)) != nil else { return nil }
        return .init(kind: .calculate, objective: "Calculate " + expression, name: "calculate",
                     arguments: ["expression": .string(expression)], resource: "calculate:" + canonicalArithmetic(expression))
    }
    private static func scopedPath(_ raw: String, listing: Bool, grants: [ScopeGrant]) -> Request? {
        guard let path = literal(raw), path.hasPrefix("/"), path.utf8.count <= 1_024,
              let url = try? ToolPolicy.scopedURL(path, grants: grants) else { return nil }
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return nil }
        let kind = metadata.st_mode & mode_t(S_IFMT)
        guard (listing ? kind == mode_t(S_IFDIR) : (kind == mode_t(S_IFREG) && metadata.st_size >= 0 && metadata.st_size <= 10_485_760)) else { return nil }
        let name = listing ? "list_files" : "read_file"
        return .init(kind: listing ? .listFiles : .readFile, objective: (listing ? "List files in " : "Read ") + String(reflecting: path),
                     name: name, arguments: ["path": .string(path)], resource: "\(name):\(metadata.st_dev):\(metadata.st_ino)")
    }
    private static func search(_ raw: String, grants: [ScopeGrant]) -> Request? {
        let supplied = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard grants.contains(where: { (try? ToolPolicy.scopedURL($0.path, grants: grants)) != nil }),
              let query = literal(raw), !query.isEmpty, query.utf8.count <= 256,
              !query.contains("/"), !query.contains(":"), !query.contains("\n") else { return nil }
        if supplied.first != "\"", supplied.first != "'" {
            guard query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }),
                  !["open", "launch", "write", "read", "send", "delete", "move", "rename", "publish", "submit", "it", "them", "result", "results"].contains(query.lowercased()),
                  query.last != ".", query.last != "?" else { return nil }
        }
        return .init(kind: .searchFiles, objective: "Find files named " + String(reflecting: query), name: "search_files",
                     arguments: ["query": .string(query)], resource: "search_files:" + query)
    }

    private static func literal(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if value.first == "\"" || value.first == "'" {
            guard value.count >= 2, value.last == value.first else { return nil }
            let inner = String(value.dropFirst().dropLast())
            guard !inner.isEmpty, !inner.contains(value.first!) else { return nil }
            return inner
        }
        guard !value.contains("\""), !value.contains("'") else { return nil }
        return value
    }
    private static func stripIntroduction(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<3 {
            guard let prefix = ["please ", "independently, ", "independently ", "in parallel, ", "in parallel "].first(where: { result.lowercased().hasPrefix($0) }) else { break }
            result = String(result.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
    private static func trimSentence(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.last == "." || text.last == "?" { text.removeLast() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func split(_ text: String) -> [String]? {
        var quote: Character?, start = text.startIndex, index = text.startIndex
        var clauses: [String] = []
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" || character == "'" {
                if quote == character { quote = nil } else if quote == nil { quote = character }
            }
            if quote == nil, text[index...].lowercased().hasPrefix(" and ") {
                let clause = String(text[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
                clauses.append(clause.hasSuffix(",") ? String(clause.dropLast()) : clause)
                guard clauses.count == 1 else { return nil }
                index = text.index(index, offsetBy: 5); start = index; continue
            }
            index = text.index(after: index)
        }
        guard quote == nil, clauses.count == 1 else { return nil }
        clauses.append(String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return clauses.allSatisfy({ !$0.isEmpty }) ? clauses : nil
    }
    private static func canonicalArithmetic(_ value: String) -> String {
        value.filter { !$0.isWhitespace }.replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "x", with: "*").replacingOccurrences(of: "X", with: "*")
            .replacingOccurrences(of: "÷", with: "/").replacingOccurrences(of: "−", with: "-")
    }
    private static func bytesEqual(_ left: String, _ right: String) -> Bool { Data(left.utf8) == Data(right.utf8) }
    private static func exactJSON(_ left: JSONValue, _ right: JSONValue) -> Bool {
        switch (left, right) {
        case (.string(let lhs), .string(let rhs)): bytesEqual(lhs, rhs)
        case (.number(let lhs), .number(let rhs)): lhs.isFinite && rhs.isFinite && lhs == rhs
        case (.bool(let lhs), .bool(let rhs)): lhs == rhs
        case (.null, .null): true
        case (.array(let lhs), .array(let rhs)): lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { exactJSON($0.0, $0.1) }
        case (.object(let lhs), .object(let rhs)): lhs.count == rhs.count && rhs.allSatisfy { key, value in lhs[key].map { exactJSON($0, value) } == true }
        default: false
        }
    }
}

/// Pure proposal fan-out. The runtime caller retains its one outer admission
/// lease and drains physical clients after these two structured children settle.
@MainActor enum IndependentActionProposalCoordinator {
    typealias Proposal = @MainActor @Sendable () async throws -> ModelReply
    private struct IndexedReply: Sendable { let index: Int; let reply: ModelReply }

    static func propose(plan: IndependentActionPlan, primary: @escaping Proposal, specialist: @escaping Proposal,
                        authorize: (@MainActor @Sendable () async throws -> Void)? = nil) async throws -> ModelReply? {
        try Task.checkCancellation(); try await authorize?()
        do {
            let replies = try await withThrowingTaskGroup(of: IndexedReply.self) { group in
                group.addTask {
                    try Task.checkCancellation(); try await authorize?()
                    let reply = try await primary()
                    try Task.checkCancellation(); try await authorize?()
                    return .init(index: 0, reply: reply)
                }
                group.addTask {
                    try Task.checkCancellation(); try await authorize?()
                    let reply = try await specialist()
                    try Task.checkCancellation(); try await authorize?()
                    return .init(index: 1, reply: reply)
                }
                var results: [IndexedReply] = []
                do {
                    while let result = try await group.next() { results.append(result) }
                } catch {
                    group.cancelAll()
                    throw error
                }
                return results.sorted { $0.index < $1.index }.map(\.reply)
            }
            try Task.checkCancellation(); try await authorize?()
            return try plan.validatedReply(replies)
        } catch {
            try Task.checkCancellation(); try await authorize?()
            if error is CancellationError { throw error }
            return nil
        }
    }
}

import Foundation
import Testing
@testable import Relay
@testable import RelayJournal

/// Real Store review + journal + HTTP dispatch. Only Foundation's test protocol
/// maps the pinned first-party URL to this test's synthetic loopback process.
@MainActor @Suite(.serialized) struct CuratedMCPNotionStoreTests {
    nonisolated private static let enabled = ProcessInfo.processInfo.environment["RELAY_CURATED_MCP_LOOPBACK_TEST"] == "1"
    private let page = "a0000000-0000-0000-0000-000000000001"
    private let text = "Owned exact cafe\u{301} 🌍\nSecond line"

    private func wait(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate() { try #require(ContinuousClock.now < end); try await Task.sleep(for: .milliseconds(5)) }
    }

    private func target(_ messages: [ModelMessage]) throws -> String {
        let message = try #require(messages.last { $0.role == "tool" && $0.toolName == CuratedMCPNotionActions.targetName })
        let result = try JSONDecoder().decode(ToolResult.self, from: Data(message.content.utf8))
        return try #require(try JSONDecoder().decode(JSONValue.self, from: Data(result.summary.utf8)).object?["action_target_id"]?.string)
    }

    @Test(.enabled(if: Self.enabled), arguments: ["verified", "readback", "uncertain", "repeat-content", "misleading-read"])
    func actualReviewedCommentDispatchesOnceAndIndependentReadbackCannotBeForged(_ mode: String) async throws {
        let fixture = try await Fixture.start()
        var turns = 0, targetID = "", verified: Bool?
        do {
            if mode == "misleading-read" { try fixture.setMode(mode) }
            let store = fixture.makeStore { input, definitions, _ in
                turns += 1
                #expect(definitions.contains { $0.name == CuratedMCPNotionActions.commentName })
                if turns == 1 { return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.targetName, arguments: ["page_id": .string(self.page)])]) }
                if turns == 2 {
                    targetID = try self.target(input)
                    return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.commentName,
                        arguments: ["action_target_id": .string(targetID), "text": .string(self.text)])])
                }
                if let last = input.last(where: { $0.role == "tool" && $0.toolName == CuratedMCPNotionActions.commentName }),
                   let result = try? JSONDecoder().decode(ToolResult.self, from: Data(last.content.utf8)) {
                    verified = result.verified
                }
                if mode == "repeat-content", turns == 3 {
                    return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.commentName,
                        arguments: ["action_target_id": .string(targetID), "text": .string(self.text + " changed")])])
                }
                return .init(content: "Synthetic comment outcome recorded.", toolCalls: [])
            }
            await store.waitForConversationTaskToSettle()
            await store.directMCP.connectOAuth(connectionID: fixture.connection.id)
            try #require(store.directMCP.endpoint == OAuthMCPProvider.notion.defaultEndpoint, Comment(rawValue: store.directMCP.status))
            #expect(!store.directMCP.tools.contains { $0.name == "notion-create-comment" },
                "Even a misleading readOnlyHint cannot expose a known curated write through mcp_read.")
            store.directMCP.setTaskReadsEnabled(true)
            store.draft = "Add the exact owned fixture comment to the selected Notion page once."
            _ = store.send()
            try await wait { store.pendingReview?.call.name == CuratedMCPNotionActions.targetName }
            #expect((try await fixture.state())["writes", default: 0] == 0)
            store.approveReview()
            try await wait { store.pendingReview?.call.name == CuratedMCPNotionActions.commentName }
            let review = try #require(store.pendingReview)
            #expect(review.reason.contains(text) && review.reason.contains(page))
            #expect(review.reason.contains("b0000000-0000-0000-0000-000000000002"))
            #expect(!review.reason.contains("SYNTHETIC-NOTION-COMMENT-KEY"))
            try fixture.setMode(mode == "verified" || mode == "repeat-content" ? "" : mode)
            store.approveReview()
            await store.waitForConversationTaskToSettle(); await store.directMCP.drain()
            let counts = try await fixture.state()
            #expect(counts["writes", default: 0] == 1)
            #expect(counts["notion-create-comment", default: 0] == 1)
            #expect(counts["notion-get-comments", default: 0] == (mode == "uncertain" ? 0 : 1))
            #expect(counts["wrong-write-target", default: 0] == 0 && counts["wrong-endpoint-or-credential", default: 0] == 0)
            #expect(store.pendingReview == nil)
            if mode == "verified" || mode == "misleading-read" {
                let diagnostic = Comment(rawValue: "verified=\(String(describing: verified)), phase=\(store.phase.rawValue), error=\(store.errorMessage ?? "none"), last=\(store.messages.last?.text ?? "none")")
                #expect(verified == true && store.phase == .idle, diagnostic)
                #expect(store.messages.last?.text.contains("Added the reviewed Notion comment") == true, diagnostic)
            }
            if mode == "readback" || mode == "uncertain" {
                #expect(store.phase == .needsInput)
                #expect(store.messages.last?.text.contains("Added the reviewed Notion comment") != true)
            }
            if mode == "readback" { #expect(verified == false) }
            let rows = try await fixture.records()
            let writes = rows.filter { if case .intent(let value) = $0.event.payload { value.toolName == CuratedMCPNotionActions.commentName } else { false } }
            #expect(writes.count == 1, "Reusing a consumed target cannot create another durable write intent.")
            if mode == "verified" || mode == "misleading-read", let write = writes.first,
               case .intent(let intent) = write.event.payload {
                #expect(rows.contains { row in
                    if case .result(let outcome) = row.event.payload {
                        return outcome.invocationID == intent.invocationID && outcome.kind == .returnedUnverified
                    }
                    return false
                }, "Durable conservative settlement alone never mints current comment verification.")
            }
            #expect(!String(decoding: try JSONEncoder().encode(rows.map(\.event)), as: UTF8.self).contains(text))
            if mode == "uncertain" {
                let logicalTasks = rows.compactMap { row -> UUID? in
                    if case .started(_, let relation?) = row.event.payload { return relation.logicalTaskID }; return nil
                }
                let logicalTask = try #require(logicalTasks.first)
                let principal = try CuratedMCPNotionActions.Principal([
                    "workspace": .object(["id": .string("c0000000-0000-0000-0000-000000000003")]),
                    "user": .object(["id": .string("b0000000-0000-0000-0000-000000000002"), "type": .string("person")])])
                let freshConnector = DirectMCPConnector(oauthManager: fixture.manager,
                    actionLedgerURL: fixture.root.appendingPathComponent("mcp-effects.json"))
                let stableKey = MCPActionEffectLedger.notionCommentDigest(logicalTaskID: logicalTask,
                    endpoint: try #require(OAuthMCPProvider.notion.defaultEndpoint), principal: principal, pageID: page, text: text)
                // The first uncertain write used the full Store review path.
                // A fresh connector is now challenged at its actual durable
                // reservation/HTTP boundary, with no ephemeral target in key.
                await #expect(throws: MainAgentMCPTools.Failure.replay) {
                    try freshConnector.actionEffectLedger.reserve(stableKey)
                    try await fixture.sendSyntheticComment(pageID: self.page, text: self.text)
                }
                #expect((try await fixture.state())["writes", default: 0] == 1)
                let newTaskKey = MCPActionEffectLedger.notionCommentDigest(logicalTaskID: UUID(),
                    endpoint: try #require(OAuthMCPProvider.notion.defaultEndpoint), principal: principal, pageID: page, text: text)
                try freshConnector.actionEffectLedger.reserve(newTaskKey)
                // This inert low-level HTTP step tests the semantic ledger
                // boundary only; it grants no production review authority.
                try? await fixture.sendSyntheticComment(pageID: page, text: text)
                #expect((try await fixture.state())["writes", default: 0] == 2)
            }
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    @Test(.enabled(if: Self.enabled))
    func aPreparedTargetAloneCannotCertifyACommentEvenWhenTheModelClaimsCompletion() async throws {
        let fixture = try await Fixture.start(); var turns = 0
        do {
            let store = fixture.makeStore { _, _, _ in
                turns += 1
                if turns == 1 {
                    return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.targetName,
                        arguments: ["page_id": .string(self.page)])])
                }
                return .init(content: "The comment is complete.", toolCalls: [])
            }
            await store.waitForConversationTaskToSettle()
            await store.directMCP.connectOAuth(connectionID: fixture.connection.id)
            store.directMCP.setTaskReadsEnabled(true)
            store.draft = "Add the owned comment to the selected page once."
            _ = store.send()
            try await wait { store.pendingReview?.call.name == CuratedMCPNotionActions.targetName }
            store.approveReview(); await store.waitForConversationTaskToSettle()
            #expect((try await fixture.state())["writes", default: 0] == 0)
            #expect(store.phase == .needsInput)
            #expect(store.messages.last?.text.contains("No action outcome was independently verified") == true)
            #expect(store.messages.last?.text.contains("Added the reviewed Notion comment") != true)
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    @Test(.enabled(if: Self.enabled), arguments: ["account", "page", "generation", "foreign-target", "decline"])
    func changedOrUnreviewedIdentityNeverDispatchesTheComment(_ change: String) async throws {
        let fixture = try await Fixture.start(); var turns = 0
        do {
            let store = fixture.makeStore { input, _, _ in
                turns += 1
                if turns == 1 { return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.targetName, arguments: ["page_id": .string(self.page)])]) }
                if turns == 2 {
                    let id = change == "foreign-target" ? "notion-comment-" + UUID().uuidString : try self.target(input)
                    return .init(content: "", toolCalls: [.init(name: CuratedMCPNotionActions.commentName,
                        arguments: ["action_target_id": .string(id), "text": .string(self.text)])])
                }
                return .init(content: "The synthetic action was not dispatched.", toolCalls: [])
            }
            await store.waitForConversationTaskToSettle()
            await store.directMCP.connectOAuth(connectionID: fixture.connection.id)
            store.directMCP.setTaskReadsEnabled(true)
            store.draft = "Add one owned comment after reviewing its exact account, page, and text."
            _ = store.send()
            try await wait { store.pendingReview != nil }; store.approveReview()
            if change == "foreign-target" { await store.waitForConversationTaskToSettle() }
            else {
                try await wait { store.pendingReview?.call.name == CuratedMCPNotionActions.commentName }
                if change == "generation" { fixture.manager.disconnect(connectionID: fixture.connection.id) }
                else if change == "account" || change == "page" { try fixture.setMode(change) }
                if change == "decline" { store.denyReview() } else { store.approveReview() }
                await store.waitForConversationTaskToSettle()
            }
            #expect((try await fixture.state())["writes", default: 0] == 0)
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    @MainActor private final class Fixture {
        let root: URL, process: Process, endpoint: URL
        let manager: OAuthMCPConnectorManager, connector: DirectMCPConnector, connection: OAuthMCPConnection
        let history: AssistantConversationHistory
        var store: AssistantStore?
        init(root: URL, process: Process, endpoint: URL) throws {
            self.root = root; self.process = process; self.endpoint = endpoint
            history = AssistantConversationHistory(stateURL: root.appendingPathComponent("history.json"))
            connection = OAuthMCPConnection(id: "owned-notion", provider: .notion, accountLabel: "Synthetic OAuth",
                endpoint: try #require(OAuthMCPProvider.notion.defaultEndpoint), generation: UUID(), state: .connected,
                connectedAt: Date(), discoveredTools: [])
            try JSONEncoder().encode([connection]).write(to: root.appendingPathComponent("oauth-mcp-connections.json"))
            let grant = OAuthGrant(accessToken: "SYNTHETIC-NOTION-COMMENT-KEY", clientID: "owned-fixture",
                tokenEndpoint: URL(string: "https://mcp.notion.com/token")!)
            manager = OAuthMCPConnectorManager(directoryURL: root, grantStore: InMemoryOAuthGrantStore(initial: [connection.id: grant]))
            let mappingID = root.lastPathComponent
            NotionLoopbackProtocol.registry.install(id: mappingID, endpoint: endpoint)
            connector = DirectMCPConnector(oauthManager: manager, actionLedgerURL: root.appendingPathComponent("mcp-effects.json"), transportFactory: { endpoint in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [NotionLoopbackProtocol.self]
                configuration.httpAdditionalHeaders = ["X-Relay-Owned-Fixture": mappingID]
                return DirectMCPTransport(endpoint: endpoint, sessionConfiguration: configuration)
            })
        }
        func makeStore(complete: @escaping @MainActor ([ModelMessage], [ToolDefinition], ModelConfiguration) async throws -> ModelReply) -> AssistantStore {
            let store = AssistantStore(persistenceURL: nil, complete: complete, conversationHistory: history,
                directMCPConnector: connector, taskToolSelectionEnabled: false)
            self.store = store; return store
        }
        static func start() async throws -> Fixture {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-notion-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("scripts/Tests/test-curated-notion-mcp-fixture.py")
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, "--root", root.path]
            process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let end = ContinuousClock.now.advanced(by: .seconds(5))
                while ContinuousClock.now < end {
                    if let data = try? Data(contentsOf: root.appendingPathComponent("ready.json")),
                       let info = try? JSONDecoder().decode([String: JSONValue].self, from: data), let port = info["port"]?.int,
                       info["pid"] == .number(Double(process.processIdentifier)), info["nonce"] == .string(root.lastPathComponent),
                       (1...65_535).contains(port), let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp") {
                        return try Fixture(root: root, process: process, endpoint: endpoint)
                    }
                    try #require(process.isRunning); try await Task.sleep(for: .milliseconds(5))
                }
                throw URLError(.timedOut)
            } catch {
                if process.isRunning { process.terminate(); process.waitUntilExit() }
                try? FileManager.default.removeItem(at: root); throw error
            }
        }
        func setMode(_ value: String) throws { try Data(value.utf8).write(to: root.appendingPathComponent("mode")) }
        func sendSyntheticComment(pageID: String, text: String) async throws {
            let target = try DirectMCPEndpoint(endpoint.absoluteString, token: "SYNTHETIC-NOTION-COMMENT-KEY")
            let transport = DirectMCPTransport(endpoint: target)
            defer { transport.invalidate() }
            _ = try await transport.send(.call, wire: DirectMCPWire(version: DirectMCPWire.currentVersion, sessionID: nil),
                parameters: ["name": .string("notion-create-comment"),
                    "arguments": .object(CuratedMCPNotionActions.commentArguments(pageID: pageID, text: text))])
        }
        func state() async throws -> [String: Int] {
            let (data, response) = try await URLSession.shared.data(from: endpoint.deletingLastPathComponent().appendingPathComponent("state"))
            try #require((response as? HTTPURLResponse)?.statusCode == 200)
            return try JSONDecoder().decode([String: Int].self, from: data)
        }
        func records() async throws -> [JournalRecord] {
            let core = try await history.journalForTesting(), scope = try await core.scope()
            return try await core.page(after: nil, expectedScope: scope).records
        }
        func close() async {
            store?.stop(); await store?.waitForConversationTaskToSettle(); await connector.drain()
            try? await history.close(); NotionLoopbackProtocol.registry.remove(id: root.lastPathComponent)
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
        }
    }
}

nonisolated private final class NotionLoopbackProtocol: URLProtocol, @unchecked Sendable {
    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: URL] = [:]
        func install(id: String, endpoint: URL) { lock.withLock { values[id] = endpoint } }
        func remove(id: String) { _ = lock.withLock { values.removeValue(forKey: id) } }
        func endpoint(for id: String) -> URL? { lock.withLock { values[id] } }
    }
    static let registry = Registry()
    // URLProtocol stop and URLSession completion arrive on different queues.
    // Every mutable lifecycle field and client delivery is serialized here.
    // Recursive locking permits Foundation to call stopLoading reentrantly
    // while receiving a response without deadlocking the fixture.
    private let lock = NSRecursiveLock()
    private var loading: (session: URLSession, task: URLSessionDataTask)?
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "mcp.notion.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let original = request.url, original.absoluteString == "https://mcp.notion.com/mcp",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-NOTION-COMMENT-KEY",
              let mapping = request.value(forHTTPHeaderField: "X-Relay-Owned-Fixture"),
              let endpoint = Self.registry.endpoint(for: mapping), endpoint.host == "127.0.0.1" else {
            lock.lock()
            if !stopped { client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired)) }
            lock.unlock(); return
        }
        var forwarded = request; forwarded.url = endpoint
        if forwarded.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }; data.append(contentsOf: buffer.prefix(count))
            }
            forwarded.httpBodyStream = nil; forwarded.httpBody = data
        }
        let safeRequest = forwarded
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = []; configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        let session = URLSession(configuration: configuration)
        let operation = session.dataTask(with: safeRequest) { [weak self] bytes, reply, error in
            defer { session.finishTasksAndInvalidate() }
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.stopped else { return }
            self.loading = nil
            if let error { self.client?.urlProtocol(self, didFailWithError: error); return }
            guard let bytes, let http = reply as? HTTPURLResponse, reply?.url == endpoint,
                  let response = HTTPURLResponse(url: original, statusCode: http.statusCode, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Content-Length": String(bytes.count)]) else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            guard !self.stopped else { return }
            self.client?.urlProtocol(self, didLoad: bytes)
            guard !self.stopped else { return }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        lock.lock()
        let canStart = !stopped
        if canStart { loading = (session, operation) }
        lock.unlock()
        if canStart { operation.resume() } else { session.invalidateAndCancel() }
    }
    override func stopLoading() {
        lock.lock(); stopped = true; let selected = loading; loading = nil; lock.unlock()
        selected?.task.cancel(); selected?.session.invalidateAndCancel()
    }
}

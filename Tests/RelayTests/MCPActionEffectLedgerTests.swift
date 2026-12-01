import Foundation
import Testing
@testable import Relay

@MainActor @Suite struct MCPActionEffectLedgerTests {
    private let page = "a0000000-0000-0000-0000-000000000001"
    private let text = "Owned exact cafe\u{301} 🌍 — private comment"
    private func principal() throws -> CuratedMCPNotionActions.Principal {
        try .init(["workspace": .object(["id": .string("c0000000-0000-0000-0000-000000000003")]),
            "user": .object(["id": .string("b0000000-0000-0000-0000-000000000002"), "type": .string("person")])])
    }
    private func key(task: UUID, text: String? = nil) throws -> Data {
        MCPActionEffectLedger.notionCommentDigest(logicalTaskID: task,
            endpoint: try #require(OAuthMCPProvider.notion.defaultEndpoint), principal: try principal(), pageID: page, text: text ?? self.text)
    }

    @Test func freshConnectorAfterUncertainEffectCannotReserveSameLogicalCommentAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-effect-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("effects.json"), task = UUID(), digest = try key(task: task)
        let first = DirectMCPConnector(oauthManager: OAuthMCPConnectorManager(directoryURL: nil), actionLedgerURL: url)
        let stale = DirectMCPConnector(oauthManager: OAuthMCPConnectorManager(directoryURL: nil), actionLedgerURL: url)
        var actualSends = 0
        // The production connector uses exactly this reservation boundary before
        // its HTTP send. Simulate an actual send whose reply is then lost.
        try first.actionEffectLedger.reserve(digest); actualSends += 1
        #expect(throws: MainAgentMCPTools.Failure.replay) { try stale.actionEffectLedger.reserve(digest) }
        let distinct = try key(task: UUID())
        try stale.actionEffectLedger.reserve(distinct)
        first.disconnect()
        let afterRestart = DirectMCPConnector(oauthManager: OAuthMCPConnectorManager(directoryURL: nil), actionLedgerURL: url)
        do { try afterRestart.actionEffectLedger.reserve(digest); actualSends += 1 }
        catch { #expect(error is MainAgentMCPTools.Failure) }
        #expect(actualSends == 1)
        #expect(throws: MainAgentMCPTools.Failure.replay) { try afterRestart.actionEffectLedger.reserve(distinct) }
        // A different explicit task has fresh user intent and still requires its
        // own real connector review; the suppression ledger does not approve it.
        try afterRestart.actionEffectLedger.reserve(key(task: UUID())); actualSends += 1
        #expect(actualSends == 2)
        let stored = try Data(contentsOf: url)
        #expect(!String(decoding: stored, as: UTF8.self).contains("private comment"))
    }

    @Test func corruptedOrUnwritableLedgerBlocksBeforeAnySendAndPreservesOriginalFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-effect-fail-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("effects.json"), bytes = Data("unreadable original".utf8)
        try bytes.write(to: url)
        let corrupt = MCPActionEffectLedger(url: url)
        #expect(corrupt.failure != nil)
        #expect(throws: (any Error).self) { try corrupt.reserve(key(task: UUID())) }
        #expect(try Data(contentsOf: url) == bytes)
        let directoryTarget = root.appendingPathComponent("directory")
        let unwritable = MCPActionEffectLedger(url: directoryTarget)
        try FileManager.default.createDirectory(at: directoryTarget, withIntermediateDirectories: false)
        var sends = 0
        do { try unwritable.reserve(key(task: UUID())); sends += 1 } catch {}
        #expect(sends == 0 && unwritable.failure != nil)
    }

    @Test func semanticIdentityDoesNotContainEphemeralTargetTransportOrProviderCallIDs() throws {
        let task = UUID(), first = try key(task: task)
        #expect(first == (try key(task: task)))
        #expect(first != (try key(task: UUID())))
        #expect(first != (try key(task: task, text: text + " changed")))
        #expect(first != (try key(task: task, text: text.replacingOccurrences(of: "e\u{301}", with: "é"))))
        let renamed = try CuratedMCPNotionActions.Principal([
            "workspace": .object(["id": .string("C0000000-0000-0000-0000-000000000003"), "name": .string("Renamed")]),
            "user": .object(["id": .string("B0000000-0000-0000-0000-000000000002"), "type": .string("person"), "name": .string("Renamed")])])
        #expect(first == MCPActionEffectLedger.notionCommentDigest(logicalTaskID: task,
            endpoint: try #require(OAuthMCPProvider.notion.defaultEndpoint), principal: renamed, pageID: page.uppercased(), text: text))
    }

    @Test func fullDurableLedgerRefusesBeforeTheHTTPBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-effect-full-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("effects.json")
        let values = (0..<MCPActionEffectLedger.maximumEntries).map { index -> String in
            var digest = Data(repeating: 0, count: 32)
            digest[0] = UInt8(index & 255); digest[1] = UInt8((index >> 8) & 255)
            return digest.base64EncodedString()
        }
        try JSONSerialization.data(withJSONObject: ["version": 1, "attempted": values]).write(to: url)
        let ledger = MCPActionEffectLedger(url: url)
        #expect(ledger.failure == nil)
        #expect(throws: MainAgentMCPTools.Failure.limit) { try ledger.reserve(Data(repeating: 255, count: 32)) }
    }
}

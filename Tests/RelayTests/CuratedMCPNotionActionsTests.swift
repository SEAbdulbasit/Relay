import Foundation
import Testing
@testable import Relay

@MainActor @Suite struct CuratedMCPNotionActionsTests {
    private let page = "A0000000-0000-0000-0000-000000000001".lowercased()
    private let user = "B0000000-0000-0000-0000-000000000002".lowercased()
    private let workspace = "C0000000-0000-0000-0000-000000000003".lowercased()
    private let comment = "D0000000-0000-0000-0000-000000000004".lowercased()
    private let text = "Owned exact cafe\u{301} 🌍\nSecond line"

    private func principal() throws -> CuratedMCPNotionActions.Principal {
        try .init(["workspace": .object(["id": .string(workspace), "name": .string("Synthetic workspace")]),
            "user": .object(["id": .string(user), "type": .string("person"), "email": .string("owned@example.invalid")])])
    }
    private func reply(page: String? = nil, user: String? = nil, text: String? = nil, id: String? = nil) -> [String: JSONValue] {
        ["structuredContent": .object(["comments": .array([.object([
            "id": .string(id ?? comment), "parent": .object(["page_id": .string(page ?? self.page)]),
            "created_by": .object(["id": .string(user ?? self.user)]),
            "rich_text": .array([.object(["type": .string("text"), "text": .object(["content": .string(text ?? self.text)])])])])])])]
    }

    @Test func exactStructuredReadbackBindsObjectAuthorPageAndCompleteUTF8() throws {
        let account = try principal()
        #expect(CuratedMCPNotionActions.verifies(reply(), id: comment, pageID: page, text: text, principal: account))
        for mismatch in [reply(page: UUID().uuidString), reply(user: UUID().uuidString),
                         reply(text: text + " altered"), reply(id: UUID().uuidString),
                         reply(text: text.replacingOccurrences(of: "e\u{301}", with: "é"))] {
            #expect(!CuratedMCPNotionActions.verifies(mismatch, id: comment, pageID: page, text: text, principal: account))
        }
        #expect(!CuratedMCPNotionActions.verifies(["content": .array([.object(["type": .string("text"),
            "text": .string("Success: \(comment) \(page) \(text)")])])], id: comment, pageID: page, text: text, principal: account))
    }

    @Test func principalUsesStableAuthenticatedIDsAndRequiresKnownUserType() throws {
        let initial = try principal()
        let renamed = try CuratedMCPNotionActions.Principal(["workspace": .object(["id": .string(workspace.uppercased()), "name": .string("Renamed")]),
            "user": .object(["id": .string(user), "type": .string("person"), "name": .string("Renamed")])])
        #expect(initial == renamed)
        #expect(throws: MainAgentMCPTools.Failure.self) {
            try CuratedMCPNotionActions.Principal(["workspace": .object(["id": .string(workspace)]),
                "user": .object(["id": .string(user), "type": .string("admin grants writes")])])
        }
    }

    @Test func documentedDiscussionIdentityFlagsAreParsedAsDataAndEntitiesCannotLoad() throws {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let xml = "<discussions page-id=\"\(page)\"><discussion url=\"discussion://\(page)/\(page)/\(comment)\"><comment id=\"\(comment)\" by-you=\"true\">\(escaped)</comment></discussion></discussions>"
        func value(_ body: String) -> [String: JSONValue] {
            ["content": .array([.object(["type": .string("text"), "text": .string(body)])])]
        }
        #expect(CuratedMCPNotionActions.verifies(value(xml), id: comment, pageID: page, text: text, principal: try principal()))
        #expect(!CuratedMCPNotionActions.verifies(value(xml.replacingOccurrences(of: "by-you=\"true\"", with: "by-you=\"false\"")),
            id: comment, pageID: page, text: text, principal: try principal()))
        #expect(!CuratedMCPNotionActions.verifies(value(xml.replacingOccurrences(of: "page-id=\"\(page)\"", with: "page-id=\"\(UUID().uuidString)\"")),
            id: comment, pageID: page, text: text, principal: try principal()))
        #expect(!CuratedMCPNotionActions.verifies(value("<!DOCTYPE x [<!ENTITY exploit SYSTEM 'file:///etc/passwd'>]>" + xml),
            id: comment, pageID: page, text: text, principal: try principal()))
    }

    @Test func onlyExactEphemeralTargetsAndBoundedPlainTextCanBeProposed() throws {
        let target = "notion-comment-" + UUID().uuidString.lowercased()
        let valid = ToolCall(name: CuratedMCPNotionActions.commentName,
            arguments: ["action_target_id": .string(target), "text": .string(text)])
        let parsed = try CuratedMCPNotionActions.comment(valid)
        #expect(parsed.targetID == target && Data(parsed.text.utf8) == Data(text.utf8))
        for invalid in [ToolCall(name: valid.name, arguments: ["action_target_id": .string(page), "text": .string(text)]),
                        ToolCall(name: valid.name, arguments: valid.arguments.merging(["discussion_id": .string(page)]) { $1 }),
                        ToolCall(name: valid.name, arguments: ["action_target_id": .string(target), "text": .string(String(repeating: "🌍", count: 401))]),
                        ToolCall(name: valid.name, arguments: ["action_target_id": .string(target), "text": .string(" ")])] {
            #expect(throws: MainAgentMCPTools.Failure.self) { try CuratedMCPNotionActions.comment(invalid) }
        }
        #expect(CuratedMCPNotionActions.commentArguments(pageID: page, text: text).keys.sorted() == ["page_id", "rich_text"])
    }

    @Test func arbitraryEndpointHasNoWriteSchemasAndForgedPageIDsCannotBindTargets() throws {
        let connector = DirectMCPConnector(oauthManager: OAuthMCPConnectorManager(directoryURL: nil))
        #expect(!connector.taskToolDefinitions.contains { $0.name == CuratedMCPNotionActions.commentName })
        #expect(CuratedMCPNotionActions.pageMatches(["structuredContent": .object(["id": .string(page)])], pageID: page))
        #expect(!CuratedMCPNotionActions.pageMatches(["structuredContent": .object(["id": .string(UUID().uuidString),
            "text": .string("Page \(page)")])], pageID: page))
        #expect(!CuratedMCPNotionActions.pageMatches(["structuredContent": .object(["url": .string("https://notion.so.attacker.invalid/\(page.replacingOccurrences(of: "-", with: ""))")])], pageID: page))
    }
}

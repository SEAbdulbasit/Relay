import CryptoKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The remote catalog never creates actions. These two app-owned schemas expose
/// one curated operation on Notion's own OAuth endpoint: a plain page comment.
nonisolated enum CuratedMCPNotionActions {
    static let targetName = "mcp_notion_comment_target"
    static let commentName = "mcp_notion_add_comment"
    static let writeRemoteNames: Set<String> = ["notion-create-comment"]
    static let remoteNames: Set<String> = ["notion-get-self", "notion-fetch", "notion-get-comments", "notion-create-comment"]
    static let maximumCommentBytes = 1_600

    static var definitions: [ToolDefinition] {
        [.init(name: targetName, description: "Review a read of a Notion page and connected account before commenting. Returns an ephemeral action_target_id; no write.", parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false), "required": .array([.string("page_id")]),
            "properties": .object(["page_id": .object(["type": .string("string"), "description": .string("Exact Notion page UUID from an authorized source.")])])])),
         .init(name: commentName, description: "Add one plain-text page comment after exact user review. Use returned action_target_id. Never retry an uncertain write; independently reads comments afterward.", parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false), "required": .array([.string("action_target_id"), .string("text")]),
            "properties": .object(["action_target_id": .object(["type": .string("string")]),
                "text": .object(["type": .string("string"), "description": .string("Exact plain text, at most 1600 UTF-8 bytes; no mentions or rich formatting.")])])]))]
    }

    static func pageID(_ call: ToolCall) throws -> String {
        guard call.name == targetName, Set(call.arguments.keys) == ["page_id"],
              let raw = call.arguments["page_id"]?.string, let id = UUID(uuidString: raw) else {
            throw MainAgentMCPTools.Failure.arguments
        }
        return id.uuidString.lowercased()
    }

    static func comment(_ call: ToolCall) throws -> (targetID: String, text: String) {
        guard call.name == commentName, Set(call.arguments.keys) == ["action_target_id", "text"],
              let target = call.arguments["action_target_id"]?.string,
              target.hasPrefix("notion-comment-"), UUID(uuidString: String(target.dropFirst(15))) != nil,
              let text = call.arguments["text"]?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maximumCommentBytes, !text.contains("\0") else {
            throw MainAgentMCPTools.Failure.arguments
        }
        return (target, text)
    }

    struct Principal: Equatable, Sendable {
        let workspaceID: String
        let userID: String
        let userType: String
        let label: String

        init(_ value: [String: JSONValue]) throws {
            let fields = value["self"]?.object ?? value
            guard let workspace = fields["workspace"]?.object, let user = fields["user"]?.object,
                  let workspaceID = workspace["id"]?.string, UUID(uuidString: workspaceID) != nil,
                  let userID = user["id"]?.string, UUID(uuidString: userID) != nil,
                  let type = user["type"]?.string, ["person", "bot"].contains(type) else {
                throw MainAgentMCPTools.Failure.unavailable
            }
            self.workspaceID = workspaceID.lowercased(); self.userID = userID.lowercased(); userType = type
            // Review IDs as well as labels: renaming is not an account change.
            label = "Workspace \(workspace["name"]?.string ?? "") [\(self.workspaceID)]\nAccount \(user["email"]?.string ?? user["name"]?.string ?? type) [\(self.userID)]"
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.workspaceID == rhs.workspaceID && lhs.userID == rhs.userID && lhs.userType == rhs.userType
        }
    }

    /// A structured response is preferred; JSON text is accepted only as a whole
    /// JSON document. Model-written summaries and substring matches are no proof.
    static func object(_ result: [String: JSONValue]) throws -> [String: JSONValue] {
        guard result["isError"] != .bool(true) else { throw DirectMCPFailure.toolError }
        if let value = result["structuredContent"]?.object { return value }
        guard case .array(let content) = result["content"], content.count == 1,
              let block = content[0].object, block["type"] == .string("text"),
              let text = block["text"]?.string, text.utf8.count <= 128 * 1_024,
              let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              let object = value.object else { throw DirectMCPFailure.reply }
        return object
    }

    static func commentArguments(pageID: String, text: String) -> [String: JSONValue] {
        ["page_id": .string(pageID), "rich_text": .array([.object([
            "type": .string("text"), "text": .object(["content": .string(text)])])])]
    }

    static func commentID(_ reply: [String: JSONValue]) -> String? {
        guard let fields = try? object(reply) else { return nil }
        let raw = fields["comment_id"]?.string ?? fields["id"]?.string
        return raw.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    static func pageMatches(_ reply: [String: JSONValue], pageID: String) -> Bool {
        guard let fields = try? object(reply) else { return false }
        if let id = fields["id"]?.string, UUID(uuidString: id)?.uuidString.lowercased() == pageID { return true }
        guard let raw = fields["url"]?.string, let url = URL(string: raw), url.scheme == "https",
              let host = url.host, host == "notion.so" || host.hasSuffix(".notion.so") || host == "notion.com" || host.hasSuffix(".notion.com") else { return false }
        let compact = pageID.replacingOccurrences(of: "-", with: "")
        return url.lastPathComponent.lowercased().hasSuffix(compact)
    }

    /// Only exact structured object evidence can verify. New/unknown output
    /// formats still produce an honest unverified outcome after the fresh read.
    static func verifies(_ reply: [String: JSONValue], id: String, pageID: String, text: String, principal: Principal) -> Bool {
        guard let fields = try? object(reply) else {
            return verifiesDiscussionXML(reply, id: id, pageID: pageID, text: text)
        }
        let values: [JSONValue]
        if case .array(let comments) = fields["comments"] ?? fields["results"] { values = comments }
        else { return verifiesDiscussionXML(reply, id: id, pageID: pageID, text: text) }
        let matching = values.filter { value in
            guard let item = value.object, let raw = item["comment_id"]?.string ?? item["id"]?.string else { return false }
            return UUID(uuidString: raw)?.uuidString.lowercased() == id
        }
        guard matching.count == 1 else { return false }
        return matching.contains { value in
            guard let item = value.object,
                  let rawID = item["comment_id"]?.string ?? item["id"]?.string,
                  UUID(uuidString: rawID)?.uuidString.lowercased() == id,
                  let author = item["created_by"]?.object?["id"]?.string,
                  UUID(uuidString: author)?.uuidString.lowercased() == principal.userID,
                  case .array(let richText) = item["rich_text"] else { return false }
            // This result came from a separately issued exact-page read. Older
            // JSON responses omit parent; when echoed it must agree exactly.
            if let parent = item["page_id"]?.string ?? item["parent"]?.object?["page_id"]?.string,
               UUID(uuidString: parent)?.uuidString.lowercased() != pageID { return false }
            var pieces: [String] = []
            for span in richText {
                guard let node = span.object, node["type"] == .string("text"),
                      let content = node["text"]?.object?["content"]?.string else { return false }
                pieces.append(content)
            }
            return Data(pieces.joined().utf8) == Data(text.utf8)
        }
    }

    /// Current MCP discussions use XML and by-you="true" rather than REST's
    /// rich_text/created_by JSON. Treat it as data, with entity loading disabled.
    private static func verifiesDiscussionXML(_ reply: [String: JSONValue], id: String, pageID: String, text: String) -> Bool {
        guard reply["isError"] != .bool(true) else { return false }
        var raw: String?
        if let fields = try? object(reply) {
            raw = fields["text"]?.string ?? fields["result"]?.string ?? fields["comments"]?.string
        }
        if raw == nil, case .array(let content) = reply["content"], content.count == 1,
           content[0].object?["type"] == .string("text") { raw = content[0].object?["text"]?.string }
        guard let raw, raw.utf8.count <= 128 * 1_024, raw.contains("<comment"),
              !raw.lowercased().contains("<!doctype"), !raw.lowercased().contains("<!entity"), !raw.contains("<?") else { return false }
        let parser = XMLParser(data: Data(("<relay>" + raw + "</relay>").utf8))
        parser.shouldResolveExternalEntities = false
        let delegate = DiscussionReadback(commentID: id, pageID: pageID, expectedText: text)
        parser.delegate = delegate
        return parser.parse() && delegate.matched && !delegate.invalid
    }
}

nonisolated private final class DiscussionReadback: NSObject, XMLParserDelegate {
    private let commentID: String, pageID: String, expectedText: String
    private var depth = 0, nodes = 0, commentDepth: Int?, content = "", eligible = false
    private var matchingIDs = 0
    private(set) var matched = false, invalid = false
    init(commentID: String, pageID: String, expectedText: String) {
        self.commentID = commentID; self.pageID = pageID; self.expectedText = expectedText
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        depth += 1; nodes += 1
        guard depth <= 32, nodes <= 4_096 else { invalid = true; parser.abortParsing(); return }
        // Some versions echo page scope on the root or discussion. An explicit
        // different scope cannot be excused by a matching body/author label.
        if name != "comment", commentDepth == nil {
            for key in ["page_id", "page-id"] {
                if let raw = attributes[key], UUID(uuidString: raw)?.uuidString.lowercased() != pageID { invalid = true }
            }
            if let raw = attributes["url"], let url = URL(string: raw), url.scheme == "discussion",
               let host = url.host, UUID(uuidString: host)?.uuidString.lowercased() != pageID { invalid = true }
        }
        guard name == "comment" else { return }
        guard commentDepth == nil else { invalid = true; parser.abortParsing(); return }
        commentDepth = depth; content = ""
        let matchesID = attributes["id"].flatMap(UUID.init(uuidString:))?.uuidString.lowercased() == commentID
        if matchesID { matchingIDs += 1; if matchingIDs > 1 { invalid = true } }
        eligible = attributes["by-you"] == "true" && matchesID
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if commentDepth != nil { content += string }
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard commentDepth != nil else { return }
        guard let string = String(data: CDATABlock, encoding: .utf8) else { invalid = true; parser.abortParsing(); return }
        content += string
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "comment", commentDepth == depth {
            if eligible, Data(content.utf8) == Data(expectedText.utf8) { matched = true }
            commentDepth = nil; content = ""; eligible = false
        }
        depth -= 1
    }
}

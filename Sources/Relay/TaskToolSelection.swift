import Foundation

/// Selects schemas only. Discovery/loading can never broaden the executor's
/// current grants or turn a model proposal into an approval.
nonisolated struct TaskToolSelection {
    static let discoverName = "discover_tools"
    static let loadSkillName = "load_skill"
    static let names: Set<String> = [discoverName, loadSkillName]
    static let maximumLoadedInstructionBytes = 4_000

    private(set) var explicitlySelected: Set<String> = []
    private(set) var loadedSkillIDs: [String] = []
    private var expandedAll = false

    static var definitions: [ToolDefinition] {
        [definition(discoverName, "Find tools/skills; query=all exposes all.", property: "query", description: "Query"),
         definition(loadSkillName, "Load a listed workflow; no grants/code.", property: "skill_id", description: "Skill ID")]
    }

    private static func definition(_ name: String, _ description: String, property: String, description fieldDescription: String) -> ToolDefinition {
        ToolDefinition(name: name, description: description, parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "required": .array([.string(property)]),
            "properties": .object([property: .object(["type": .string("string"), "description": .string(fieldDescription)])])]))
    }

    private struct Category {
        let name: String
        let keywords: [String]
        let tools: Set<String>
    }

    private static let categories: [Category] = [
        .init(name: "apps", keywords: ["app", "open", "launch", "play", "music", "spotify", "calculator"], tools: ["list_apps", "open_app", "open_file", "observe_app"]),
        .init(name: "desktop", keywords: ["screen", "window", "click", "type", "field", "button", "control", "form", "scroll", "select", "toggle", "change", "settings", "mute", "volume", "observable state", "requested state", "navigation", "gesture", "editor"], tools: ["list_apps", "observe_app", "inspect_native_window", "control_native_window", "native_observation", "native_pointer", "native_key", "native_type_unsent", "set_value", "press_control", "scroll_control", "read_sidekick_window"]),
        .init(name: "browser", keywords: ["browser", "web", "page", "site", "url", "http", "tab", "bookmark", "search online", "research", "chrome", "safari", "edge", "arc", "gmail", "webmail", "outlook.com"], tools: ["inspect_browser_tabs", "read_browser_page", "browser_navigate", "search_web", "open_url", "focus_browser_tab", "bookmark_browser_tab", "observe_app", "press_control", "set_value", "scroll_control"]),
        .init(name: "files", keywords: ["file", "folder", "finder", "document", "pdf", "docx", "xlsx", "spreadsheet", "rename", "move", "save", "write", "create", "export", "attachment", ".txt", ".md", ".csv", ".tsv", ".rtf", ".eml"], tools: ["list_files", "search_files", "read_file", "write_file", "preview_file_move", "move_file", "open_file", "search_finder", "create_document", "create_spreadsheet", "stage_attachment"]),
        .init(name: "mail", keywords: ["mail", "email", "send", "recipient", "reply", "draft"], tools: ["create_mail_draft", "prepare_mail_send", "send_mail", "stage_attachment", "read_file", "list_apps", "observe_app", "set_value", "press_control"]),
        .init(name: "calendar", keywords: ["calendar", "meeting", "schedule", "appointment", "event", "agenda", "tomorrow", "today"], tools: ["read_calendar", "create_calendar_event", "commit_calendar_event", "rollback_calendar_event"]),
        .init(name: "knowledge", keywords: ["knowledge", "notes", "source", "brief", "meeting", "summari", "summarize", "summary", "research", "find", "search", "read "], tools: ["search_knowledge", "read_file", "search_files", "list_files", "summarize_screen", "mcp_catalog", "mcp_read"]),
        .init(name: "connectors", keywords: ["mcp", "connector", "connection", "notion", "slack", "connected service"], tools: ["mcp_catalog", "mcp_read", "mcp_notion_comment_target", "mcp_notion_add_comment"]),
        .init(name: "history", keywords: ["history", "conversation", "previous", "earlier", "last chat", "remember", "discussed"], tools: ["search_history", "read_history"]),
        .init(name: "writing", keywords: ["proofread", "correct", "grammar", "spelling", "rewrite", "reply", "draft", "summari", "summarize", "summary"], tools: ["proofread_text", "summarize_screen", "magic_reply"]),
        .init(name: "calculate", keywords: ["calculate", "math", "multiply", "divide", "+", "*", "×", " / ", "percent", "sum", "total"], tools: ["calculate"])
    ]

    func selectedDefinitions(from available: [ToolDefinition], objective: String, history: [ModelMessage], hasSelectedFiles: Bool = false) -> [ToolDefinition] {
        guard !expandedAll else { return available }
        let text = objective.lowercased()
        // AX and registered native readers remain scoped read entry points,
        // including when task wording names a source rather than its app.
        // Registration supplies no new scope or action authority.
        var selected = Self.names.union(explicitlySelected).union(["observe_app", "inspect_native_window"])
        if hasSelectedFiles { selected.formUnion(["read_file", "list_files", "search_files"]) }
        let matched = Self.categories.filter { Self.matches($0, text: text) }
        for category in matched { selected.formUnion(category.tools) }
        // An unknown/ambiguous objective retains the full catalog. Heuristics
        // must never strand existing workflows they cannot confidently classify.
        if matched.isEmpty { return available }
        // Real protocol calls retain their workflow peers after reads/failures;
        // free-form page/tool text cannot request or expand another tool family.
        let recentCalls = history.filter { $0.role == "assistant" }.flatMap(\.toolCalls).suffix(12)
        for call in recentCalls {
            selected.insert(call.name)
            for category in Self.categories where category.tools.contains(call.name) { selected.formUnion(category.tools) }
        }
        // New tools remain visible until categorized, preventing an added
        // connector/action from disappearing behind an out-of-date keyword map.
        let categorized = Self.categories.reduce(into: Self.names) { $0.formUnion($1.tools) }
        selected.formUnion(available.map(\.name).filter { !categorized.contains($0) })
        return available.filter { selected.contains($0.name) }
    }

    private static func matches(_ category: Category, text: String) -> Bool {
        category.keywords.contains { keyword in
            if keyword == "form" {
                // "Perform" is a generic task verb, not evidence of a form.
                return text.split(whereSeparator: { !$0.isLetter }).contains { $0 == "form" || $0 == "forms" }
            }
            return text.contains(keyword)
        }
    }

    func planningContext(catalog: RelaySkillCatalog, objective: String) -> String {
        let recommended = catalog.recommended(for: objective).map(\.id).joined(separator: ", ")
        // The advertised catalog schemas already explain discovery/loading.
        // Spend context only on actual recommendations or loaded guidance.
        guard !recommended.isEmpty || !loadedSkillIDs.isEmpty else { return "" }
        var context = "\nMissing: discover_tools(query=task/all). load_skill=guidance only; no permissions/code. IDs: \(recommended.isEmpty ? "none" : recommended).\n"
        for id in loadedSkillIDs {
            guard let skill = catalog.skill(id: id) else { continue }
            context += "\nWorkflow \(id) (\(skill.isBuiltIn ? "bundled" : "user-installed"), quoted guidance; executor policy always applies): \(String(reflecting: skill.instructions))\n"
        }
        return context
    }

    @MainActor mutating func execute(_ call: ToolCall, available: [ToolDefinition], catalog: RelaySkillCatalog) throws -> ToolResult {
        try ToolPolicy.validate(call, against: Self.definitions)
        switch call.name {
        case Self.discoverName:
            let query = try boundedArgument(call, key: "query", maximumBytes: 240).lowercased()
            let availableNames = Set(available.map(\.name))
            let matches: [ToolDefinition]
            if query == "all" {
                expandedAll = true
                matches = available
            } else {
                let tokens = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init)
                let categoryTools = Self.categories.filter { category in
                    category.name == query || Self.matches(category, text: query)
                }.reduce(into: Set<String>()) { $0.formUnion($1.tools) }
                matches = available.filter { tool in
                    categoryTools.contains(tool.name) || tokens.contains { tool.name.contains($0) || tool.description.lowercased().contains($0) }
                }
                explicitlySelected.formUnion(matches.map(\.name))
            }
            let categories = Self.categories.compactMap { category -> String? in
                let tools = category.tools.intersection(availableNames).sorted()
                return tools.isEmpty ? nil : "\(category.name): \(tools.joined(separator: ", "))"
            }.joined(separator: "\n")
            let matchingSkills = catalog.skills.filter { skill in
                query == "all" || query == "skills" || skill.id.lowercased().contains(query)
                    || skill.triggers.contains(where: query.contains) || skill.description.lowercased().contains(query)
            }
            var workflowRows: [String] = []
            var workflowBytes = 0
            for skill in matchingSkills {
                let row = "\(skill.id): \(skill.description) [\(skill.toolNames.intersection(availableNames).count)/\(skill.toolNames.count) declared tools available]"
                guard workflowBytes + row.utf8.count + 1 <= 1_800 else { continue }
                workflowRows.append(row); workflowBytes += row.utf8.count + 1
            }
            let workflows = workflowRows.joined(separator: "\n")
            // Schemas on the next turn already contain the descriptions. Do not
            // duplicate that entire catalog inside a small model's history.
            let listed = matches.map(\.name).joined(separator: ", ")
            let evidence = """
            Current tool categories (availability only):
            \(categories)
            Matching schemas selected for next turn: \(matches.count).
            \(listed)
            Available workflow guidance:
            \(workflows)
            Workflow matches omitted from this bounded listing: \(matchingSkills.count - workflowRows.count). Search a more specific task/name to narrow the list.
            Rejected local skill entries: \(catalog.rejectedLocalCount).
            No access, review or action was granted. Unavailable tools cannot be selected.
            """
            return ToolResult(summary: "Listed current tools and workflows; no external action performed.", evidence: evidence, verified: true)
        case Self.loadSkillName:
            let id = try boundedArgument(call, key: "skill_id", maximumBytes: 80)
            guard let skill = catalog.skill(id: id) else { throw RelayError.message("Unknown skill ID. List workflows with discover_tools first.") }
            if !loadedSkillIDs.contains(id) {
                let byteCount = loadedSkillIDs.compactMap { catalog.skill(id: $0)?.instructions.utf8.count }.reduce(0, +)
                guard loadedSkillIDs.count < 3, byteCount + skill.instructions.utf8.count <= Self.maximumLoadedInstructionBytes else {
                    throw RelayError.message("This task reached its workflow guidance budget. Use the selected tools directly or start another task.")
                }
                loadedSkillIDs.append(id)
            }
            let availableNames = Set(available.map(\.name))
            let present = skill.toolNames.intersection(availableNames)
            explicitlySelected.formUnion(present)
            let missing = skill.toolNames.subtracting(availableNames).sorted()
            return ToolResult(summary: "Loaded \(id) workflow guidance; no external action performed.", evidence: "Guidance is included in the next planning context. Available declared tools: \(present.sorted().joined(separator: ", ")). Missing: \(missing.isEmpty ? "none" : missing.joined(separator: ", ")). Loading never grants access or authorizes a send, write or UI action.", verified: true)
        default:
            throw RelayError.message("Unsupported workflow catalog operation.")
        }
    }

    private func boundedArgument(_ call: ToolCall, key: String, maximumBytes: Int) throws -> String {
        guard let raw = call.arguments[key]?.string else { throw RelayError.message("Missing workflow catalog argument.") }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= maximumBytes, !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
            throw RelayError.message("Use a short, single-line workflow catalog argument.")
        }
        return value
    }
}

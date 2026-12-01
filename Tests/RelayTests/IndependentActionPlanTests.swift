import Foundation
import Testing
@testable import Relay

@MainActor struct IndependentActionPlanTests {
    private var available: [ToolDefinition] { MacTools.definitions }
    private func plan(_ objective: String, grants: [ScopeGrant] = []) -> IndependentActionPlan? {
        .make(messages: [.init(role: "system", content: "Existing scope and review policy."), .init(role: "user", content: objective)],
              available: available, grants: grants)
    }
    private func reply(_ lane: IndependentActionPlan.Lane, id: String = "provider-call") -> ModelReply {
        var call = lane.expectedCall; call.id = id
        return .init(content: "", toolCalls: [call])
    }
    private struct Files {
        let root: URL, first: URL, second: URL, spaced: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-independent-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            first = root.appendingPathComponent("a.txt"); second = root.appendingPathComponent("b.txt")
            spaced = root.appendingPathComponent("brief and notes.txt")
            for file in [first, second, spaced] { try Data("Synthetic selected source".utf8).write(to: file) }
        }
        var grants: [ScopeGrant] { [.init(path: root.path)] }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func naturalIndependentRequestsGetTwoExactReadOnlyLanes() throws {
        let pair = try #require(plan("Calculate 7 + 3 and calculate 9 * 2"))
        #expect(pair.lanes.count == 2 && pair.synthesisTail == nil)
        #expect(pair.lanes[0].expectedCall.arguments == ["expression": .string("7 + 3")])
        #expect(pair.lanes[1].expectedCall.arguments == ["expression": .string("9 * 2")])
        #expect(pair.lanes.allSatisfy { $0.tools.map(\.name) == ["calculate"] })
        let mixed = try #require(plan("Please list installed apps and calculate 6 × 7"))
        #expect(mixed.lanes.map(\.expectedCall.name) == ["list_apps", "calculate"])
        #expect(plan("Calculate 7 + 3 and 9 * 2") != nil)
        #expect(plan("Open Mail and calculate 6 * 7") == nil, "UI mutation proposals stay with the ordinary planner.")
    }

    @Test func synthesisTailKeepsOriginalGoalButDoesNotTurnDependentActionsIntoIndependentOnes() throws {
        let objective = "Calculate 7 + 3 and calculate 9 * 2, then add the results."
        let pair = try #require(plan(objective))
        #expect(pair.originalObjective == objective && pair.synthesisTail == "then add the results")
        #expect(pair.lanes.map(\.objective) == ["Calculate 7 + 3", "Calculate 9 * 2"])
        for dependent in [
            "Calculate 7 + 3 then multiply the result by 2",
            "Calculate 7 + 3 and calculate the result * 2",
            "Calculate 7 + 3 and calculate 9 * 2, then add the results if positive",
            "Calculate 7 + 3 and calculate 9 * 2, then add the results without rounding",
            "Do not calculate 7 + 3 and calculate 9 * 2",
            "Calculate 7 + 3 and calculate 9 * 2, but do not show the second result",
            "Calculate 7 + 3 and calculate 9 * 2 and calculate 4 * 5"
        ] { #expect(plan(dependent) == nil) }
    }

    @Test func exactScopedFilePairsAndQuoteAwarePathsRemainUseful() throws {
        let files = try Files(); defer { files.remove() }
        for objective in [
            "Read \(files.first.path) and \(files.second.path)",
            "Read \(files.first.path) and read \(files.second.path)",
            "Read both \(files.first.path) and \(files.second.path), then compare them"
        ] {
            let pair = try #require(plan(objective, grants: files.grants))
            #expect(pair.lanes.map(\.expectedCall.name) == ["read_file", "read_file"])
            #expect(pair.lanes[0].expectedCall.arguments["path"] == .string(files.first.path))
            #expect(pair.lanes[1].expectedCall.arguments["path"] == .string(files.second.path))
        }
        let quoted = try #require(plan("Read \"\(files.spaced.path)\" and \"\(files.second.path)\", then summarize them", grants: files.grants))
        #expect(quoted.lanes[0].expectedCall.arguments["path"] == .string(files.spaced.path))
        #expect(plan("Read \(files.first.path) and \(files.second.path)") == nil)
        #expect(plan("Read \(files.first.path) and \(files.first.path)", grants: files.grants) == nil)
        let listed = try #require(plan("List files in \(files.root.path) and calculate 4 + 5", grants: files.grants))
        #expect(listed.lanes.map(\.expectedCall.name) == ["list_files", "calculate"])
    }

    @Test func ordinaryMacPathAliasesRemainScopedAndSymlinkEscapesDoNotEnterParallelPlanning() throws {
        let files = try Files(); defer { files.remove() }
        let canonicalFirst = try ToolPolicy.canonicalURL(files.first.path)
        let canonicalSecond = try ToolPolicy.canonicalURL(files.second.path)
        let aliasFirst = canonicalFirst.path.hasPrefix("/private/") ? String(canonicalFirst.path.dropFirst("/private".count)) : files.first.path
        let pair = try #require(plan("Read \(aliasFirst) and \(canonicalSecond.path)", grants: files.grants))
        #expect(pair.lanes[0].expectedCall.arguments["path"] == .string(aliasFirst), "Caller spelling is retained after ordinary canonical scope admission.")
        #expect(plan("Read \(aliasFirst) and \(canonicalFirst.path)", grants: files.grants) == nil)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("relay-independent-outside-" + UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("Unselected source".utf8).write(to: outside)
        let link = files.root.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(plan("Read \(files.first.path) and \(link.path)", grants: files.grants) == nil)
    }

    @Test func filenameSearchRequiresLiteralNamesAndNeverInheritsAnotherActionAsAQuery() throws {
        let files = try Files(); defer { files.remove() }
        let pair = try #require(plan("Find files named report.txt and invoice-00042.csv", grants: files.grants))
        #expect(pair.lanes.map(\.expectedCall.name) == ["search_files", "search_files"])
        #expect(pair.lanes[1].expectedCall.arguments == ["query": .string("invoice-00042.csv")])
        let spaced = try #require(plan("Find files named \"quarterly report\" and \"café notes\"", grants: files.grants))
        #expect(spaced.lanes[0].expectedCall.arguments["query"] == .string("quarterly report"))
        for ambiguous in [
            "Find files named report and open Mail", "Find files named report and open",
            "Find files named quarterly report and invoice", "Find files named report and send mail",
            "Find files named report and delete it", "Find files named report and invoice, but only current files"
        ] { #expect(plan(ambiguous, grants: files.grants) == nil) }
        #expect(plan("Find files named report and invoice") == nil)
    }

    @Test func oldHistoryAndQuotedSystemTextCannotSupplyTheSplit() {
        let objective = "Calculate 7 + 3 and calculate 9 * 2"
        for prior in [ModelMessage(role: "assistant", content: objective),
                      ModelMessage(role: "tool", content: objective, toolCallID: "old", toolName: "read_file")] {
            #expect(IndependentActionPlan.make(messages: [prior, .init(role: "user", content: objective)], available: available, grants: []) == nil)
        }
        #expect(IndependentActionPlan.make(messages: [.init(role: "system", content: objective), .init(role: "user", content: "Please handle it")], available: available, grants: []) == nil)
        #expect(IndependentActionPlan.make(messages: [.init(role: "user", content: objective, toolCalls: [.init(name: "calculate", arguments: [:])])], available: available, grants: []) == nil)
    }

    @Test func exactProposalValidationRejectsChangedInputsAndReissuesUniqueOrderedIdentities() throws {
        let pair = try #require(plan("Calculate 7 + 3 and calculate 9 * 2"))
        let first = reply(pair.lanes[0], id: "same-provider-id"), second = reply(pair.lanes[1], id: "same-provider-id")
        let accepted = try pair.validatedReply([first, second])
        #expect(accepted.content.isEmpty && accepted.toolCalls.map(\.id) == pair.lanes.map(\.expectedCall.id))
        #expect(Set(accepted.toolCalls.map(\.id)).count == 2 && accepted.toolCalls.allSatisfy { $0.id != "same-provider-id" })
        var changed = second
        changed.toolCalls[0].arguments["expression"] = .string("9 * 3")
        #expect(throws: (any Error).self) { try pair.validatedReply([first, changed]) }
        changed.toolCalls[0].arguments = ["expression": .string("9*2")]
        #expect(try pair.validatedReply([first, changed]).toolCalls[1].arguments == pair.lanes[1].expectedCall.arguments)
        changed.toolCalls.append(first.toolCalls[0])
        #expect(throws: (any Error).self) { try pair.validatedReply([first, changed]) }
        #expect(throws: (any Error).self) { try pair.validatedReply([first]) }
    }

    @Test func UnicodeQueriesAndReadPathsAreComparedAsExactUTF8RatherThanCanonicalStringEquality() throws {
        let files = try Files(); defer { files.remove() }
        let pair = try #require(plan("Find files named \"cafe\u{301}\" and invoice", grants: files.grants))
        let first = reply(pair.lanes[0]), second = reply(pair.lanes[1])
        var changed = first
        changed.toolCalls[0].arguments["query"] = .string("café")
        #expect(throws: (any Error).self) { try pair.validatedReply([changed, second]) }
        let reads = try #require(plan("Read \(files.first.path) and \(files.second.path)", grants: files.grants))
        var switched = reply(reads.lanes[1])
        switched.toolCalls[0].arguments["path"] = .string(files.first.path)
        #expect(throws: (any Error).self) { try reads.validatedReply([reply(reads.lanes[0]), switched]) }
    }

    @Test func laneInputsKeepSystemScopeAndOnlyTheirOwnRequest() throws {
        let pair = try #require(plan("Calculate 7 + 3 and calculate 9 * 2, then add the results"))
        let system = ModelMessage(role: "system", content: "Existing selected-scope policy marker.")
        let first = pair.lanes[0].messages(system: system), second = pair.lanes[1].messages(system: system)
        #expect(first.first?.content.contains(system.content) == true && second.first?.content.contains(system.content) == true)
        #expect(first.last?.content == "Calculate 7 + 3" && second.last?.content == "Calculate 9 * 2")
        #expect(!first.contains { $0.content.contains("9 * 2") } && !second.contains { $0.content.contains("7 + 3") })
        #expect(pair.lanes[0].messages(system: .init(role: "tool", content: "Untrusted context")).isEmpty)
    }
}

import Foundation
import Testing
@testable import Relay

struct RelaySkillCatalogTests {
    private func document(body: String = "Read selected evidence. Keep normal reviews.", extra: String = "") -> Data {
        Data("""
        ---
        name: research-helper
        description: Inspect authorized evidence.
        tools: [read_file, search_knowledge, nonexistent_action]
        triggers: [research, brief]
        \(extra)
        ---
        \(body)
        """.utf8)
    }

    @Test func localSkillMetadataCannotRegisterCommandsOrOverrideBuiltinIdentity() throws {
        let skill = try RelaySkill.parse(document(), isBuiltIn: false)
        #expect(skill.id == "local.research-helper")
        #expect(skill.toolNames.contains("nonexistent_action"), "Names remain declarations, never native registrations")
        #expect(throws: RelaySkill.Failure.self) { try RelaySkill.parse(document(extra: "command: rm -rf"), isBuiltIn: false) }
        #expect(throws: RelaySkill.Failure.self) { try RelaySkill.parse(document(extra: "name: duplicate"), isBuiltIn: false) }
        #expect(throws: RelaySkill.Failure.self) { try RelaySkill.parse(document(body: String(repeating: "x", count: RelaySkill.maximumInstructionBytes + 1)), isBuiltIn: false) }
        #expect(throws: RelaySkill.Failure.self) { try RelaySkill.parse(Data([0xff, 0xfe]), isBuiltIn: false) }
    }

    @Test func explicitDirectoryImportRejectsLinksAndOversizedFilesWithoutScanningOutside() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-skill-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let valid = root.appendingPathComponent("valid")
        try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: false)
        try document().write(to: valid.appendingPathComponent("SKILL.md"))
        let oversized = root.appendingPathComponent("oversized")
        try FileManager.default.createDirectory(at: oversized, withIntermediateDirectories: false)
        try Data(repeating: 65, count: RelaySkill.maximumFileBytes + 1).write(to: oversized.appendingPathComponent("SKILL.md"))
        let fileLink = root.appendingPathComponent("file-link")
        try FileManager.default.createDirectory(at: fileLink, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fileLink.appendingPathComponent("SKILL.md"), withDestinationURL: valid.appendingPathComponent("SKILL.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("directory-link"), withDestinationURL: valid)
        let catalog = RelaySkillCatalog.loadLocal(directory: root)
        #expect(catalog.skills.map(\.id) == ["local.research-helper"])
        #expect(catalog.rejectedLocalCount == 3)
        let linkedRoot = root.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: valid)
        #expect(RelaySkillCatalog.loadLocal(directory: linkedRoot).skills.isEmpty)
    }

    @Test func bundledWorkflowRecommendationsUseTaskTextAndNeverAutoloadLocalInstructions() throws {
        let builtins = RelaySkillCatalog.loadDefault(includeLocalSkills: false)
        let local = try RelaySkill.parse(document(), isBuiltIn: false)
        let catalog = RelaySkillCatalog(skills: builtins.skills + [local])
        #expect(catalog.recommended(for: "Research a website").contains { $0.id == "browser-research" })
        #expect(!catalog.recommended(for: "Research a brief").contains { $0.id.hasPrefix("local.") })
        #expect(catalog.skills.allSatisfy { !$0.instructions.isEmpty })
    }
}

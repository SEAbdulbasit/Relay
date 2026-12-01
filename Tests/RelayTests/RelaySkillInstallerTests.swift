import Foundation
import Testing
@testable import Relay

struct RelaySkillInstallerTests {
    private let fixture = """
    ---
    name: invoice-review
    description: Review an explicitly selected invoice.
    tools: [read_file, calculate]
    triggers: [invoice]
    ---
    Read the granted file, preserve exact identifiers, and calculate totals with the calculator.
    """

    @Test func importingInstallsBoundedGuidanceWithoutReplacingExistingWorkflow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("SKILL.md"), destination = root.appendingPathComponent("skills")
        try Data(fixture.utf8).write(to: source)
        let skill = try RelaySkillInstaller.install(from: source, in: destination)
        #expect(skill.id == "local.invoice-review")
        #expect(RelaySkillCatalog.loadLocal(directory: destination).skills.map(\.id) == [skill.id])
        #expect(throws: (any Error).self) { try RelaySkillInstaller.install(from: source, in: destination) }
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.appendingPathComponent("invoice-review/SKILL.md").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func importRejectsExecutableMetadataAndLinkedDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("SKILL.md")
        try Data(fixture.replacingOccurrences(of: "tools:", with: "execute:").utf8).write(to: source)
        #expect(throws: (any Error).self) { try RelaySkillInstaller.install(from: source, in: root.appendingPathComponent("skills")) }
        try Data(fixture.utf8).write(to: source)
        let outside = root.appendingPathComponent("outside"), link = root.appendingPathComponent("skills-link")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(throws: (any Error).self) { try RelaySkillInstaller.install(from: source, in: link) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func seventeenthImportCannotDisplaceAnExistingCatalogEntry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("SKILL.md"), destination = root.appendingPathComponent("skills")
        for index in 0..<16 {
            try Data(fixture.replacingOccurrences(of: "name: invoice-review", with: "name: invoice-\(index)").utf8).write(to: source)
            _ = try RelaySkillInstaller.install(from: source, in: destination)
        }
        let original = RelaySkillCatalog.loadLocal(directory: destination).skills.map(\.id)
        try Data(fixture.utf8).write(to: source)
        #expect(throws: (any Error).self) { try RelaySkillInstaller.install(from: source, in: destination) }
        #expect(RelaySkillCatalog.loadLocal(directory: destination).skills.map(\.id) == original)
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("invoice-review").path))
    }
}

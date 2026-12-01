import Foundation

nonisolated enum RelaySkillInstaller {
    /// Explicit user-selected declarative file. Never fetches URLs, evaluates
    /// scripts, or overwrites a previously installed workflow.
    static func install(from source: URL, in directory: URL = RelaySkillCatalog.localDirectory) throws -> RelaySkill {
        let data = try LocalStateFile.read(source, maximumBytes: RelaySkill.maximumFileBytes)
        let skill = try RelaySkill.parse(data, isBuiltIn: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isSymbolicLink != true else {
            throw LocalPrivateFileWriteError.unsafeDestination
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { !$0.hasPrefix(".") && $0 != "README.md" }
        guard entries.count < 16 else {
            throw RelayError.message("The local skill catalog has 16 entries. Remove an unused entry before importing another workflow.")
        }
        let folder = directory.appendingPathComponent(String(skill.id.dropFirst("local.".count)), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try LocalPrivateFileWriter.write(data: data, to: folder.appendingPathComponent("SKILL.md"),
            maximumBytes: RelaySkill.maximumFileBytes, createOnly: true)
        guard RelaySkillCatalog.loadLocal(directory: directory).skills.contains(where: { $0 == skill }) else {
            throw RelayError.message("The imported file could not be admitted to the local workflow catalog. Inspect its folder before trying again.")
        }
        return skill
    }
}

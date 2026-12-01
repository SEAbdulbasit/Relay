import Darwin
import Foundation

/// Declarative workflow guidance. A skill never supplies executable code, tool
/// schemas, grants, accounts or permission to skip a review.
nonisolated struct RelaySkill: Equatable, Sendable {
    let id: String
    let description: String
    let toolNames: Set<String>
    let triggers: [String]
    let instructions: String
    let isBuiltIn: Bool

    static let maximumFileBytes = 8_192
    static let maximumInstructionBytes = 4_000

    enum Failure: Error, LocalizedError {
        case invalidDocument, invalidMetadata, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidDocument: "Use a UTF-8 SKILL.md with a simple name, description, tools and triggers frontmatter."
            case .invalidMetadata: "Skill metadata is invalid or contains unsupported fields. Skills cannot register code or tools."
            case .tooLarge: "The skill exceeds Relay’s bounded workflow size."
            }
        }
    }

    static func parse(_ data: Data, isBuiltIn: Bool) throws -> Self {
        guard data.count <= maximumFileBytes else { throw Failure.tooLarge }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw Failure.invalidDocument }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { throw Failure.invalidDocument }
        var metadata: [String: String] = [:]
        for line in lines[1..<end] where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw Failure.invalidMetadata }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard ["name", "description", "tools", "triggers"].contains(key), metadata[key] == nil else { throw Failure.invalidMetadata }
            metadata[key] = value
        }
        guard let name = metadata["name"], validIdentifier(name, maximumBytes: 64),
              let description = metadata["description"], !description.isEmpty, description.utf8.count <= 240 else { throw Failure.invalidMetadata }
        let tools = try list(metadata["tools"] ?? "[]", limit: 32)
        let triggers = try list(metadata["triggers"] ?? "[]", limit: 16)
        guard tools.allSatisfy({ validToolName($0) }), triggers.allSatisfy({ $0.utf8.count <= 64 }) else { throw Failure.invalidMetadata }
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw Failure.invalidDocument }
        guard body.utf8.count <= maximumInstructionBytes else { throw Failure.tooLarge }
        return Self(id: isBuiltIn ? name : "local.\(name)", description: description,
            toolNames: Set(tools), triggers: triggers.map { $0.lowercased() }, instructions: body, isBuiltIn: isBuiltIn)
    }

    private static func list(_ text: String, limit: Int) throws -> [String] {
        guard text.hasPrefix("["), text.hasSuffix("]") else { throw Failure.invalidMetadata }
        let values = text.dropFirst().dropLast().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard values.count <= limit, values.allSatisfy({ !$0.isEmpty && !$0.contains("\"") && !$0.contains("'") }) else { throw Failure.invalidMetadata }
        return values
    }

    private static func validIdentifier(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumBytes && value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    private static func validToolName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 && value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }
}

nonisolated struct RelaySkillCatalog: Sendable {
    let skills: [RelaySkill]
    let rejectedLocalCount: Int

    static let builtInNames = ["browser-research", "calendar-planning", "file-organization", "mail-draft", "meeting-brief", "native-app-task", "write-document"]
    static var localDirectory: URL { URL.applicationSupportDirectory.appending(path: "Relay/Skills", directoryHint: .isDirectory) }

    init(skills: [RelaySkill], rejectedLocalCount: Int = 0) {
        self.skills = skills.sorted { $0.id < $1.id }
        self.rejectedLocalCount = rejectedLocalCount
    }

    static func loadDefault(includeLocalSkills: Bool) -> Self {
        var skills: [RelaySkill] = builtInNames.compactMap { name in
            guard let url = Bundle.module.url(forResource: "SKILL", withExtension: "md", subdirectory: "Skills/\(name)"),
                  let data = try? Data(contentsOf: url), let skill = try? RelaySkill.parse(data, isBuiltIn: true) else { return nil }
            return skill
        }
        guard includeLocalSkills else { return Self(skills: skills) }
        let local = loadLocal(directory: localDirectory)
        skills += local.skills
        return Self(skills: skills, rejectedLocalCount: local.rejectedLocalCount)
    }

    /// Installing a directory here is an explicit local configuration action.
    /// Open relative to held directory descriptors; links and nonregular files
    /// cannot redirect a skill read. No recursive scan or script execution.
    static func loadLocal(directory: URL) -> Self {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return Self(skills: []) }
        defer { close(root) }
        guard let stream = fdopendir(dup(root)) else { return Self(skills: []) }
        defer { closedir(stream) }
        var names: [String] = []
        var scanned = 0
        while let entry = readdir(stream), scanned < 64 {
            scanned += 1
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if !name.hasPrefix("."), name != "README.md" { names.append(name) }
        }
        var skills: [RelaySkill] = []
        var rejected = 0
        for name in names.sorted().prefix(16) {
            let child = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { rejected += 1; continue }
            defer { close(child) }
            let file = openat(child, "SKILL.md", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { rejected += 1; continue }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size > 0, info.st_size <= RelaySkill.maximumFileBytes,
                  let data = try? handle.read(upToCount: RelaySkill.maximumFileBytes + 1),
                  let skill = try? RelaySkill.parse(data, isBuiltIn: false),
                  !skills.contains(where: { $0.id == skill.id }) else { rejected += 1; continue }
            skills.append(skill)
        }
        return Self(skills: skills, rejectedLocalCount: rejected)
    }

    func skill(id: String) -> RelaySkill? { skills.first { $0.id == id } }

    func recommended(for objective: String) -> [RelaySkill] {
        let text = objective.lowercased()
        var ranked: [(skill: RelaySkill, score: Int)] = []
        for skill in skills where skill.isBuiltIn {
            let score = skill.triggers.filter { text.contains($0) }.count
            if score > 0 { ranked.append((skill: skill, score: score)) }
        }
        ranked.sort { left, right in
            left.score == right.score ? left.skill.id < right.skill.id : left.score > right.score
        }
        return ranked.prefix(2).map { $0.skill }
    }
}

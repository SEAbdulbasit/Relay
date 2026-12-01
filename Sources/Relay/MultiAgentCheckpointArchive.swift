import CryptoKit
import Foundation

/// Private bounded storage for goal-only scheduling metadata. Restoring an entry
/// is not a resume, source grant, accepted tool call, or approval.
@MainActor final class MultiAgentCheckpointArchive {
    nonisolated struct Entry: Codable, Sendable {
        let threadID: UUID
        let runID: UUID
        let goal: String
        let snapshot: MultiAgentStepCheckpoint.Snapshot
    }
    nonisolated private struct State: Codable {
        var version = 1
        var entries: [UUID: Entry] = [:]
    }
    private var state = State()
    private(set) var failure: String?
    let url: URL?
    static let maximumBytes = 2 * 1_024 * 1_024

    init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let value = try JSONDecoder().decode(State.self, from: LocalStateFile.read(url, maximumBytes: Self.maximumBytes))
            guard value.version == 1, value.entries.count <= 60 else { throw MultiAgentStepCheckpoint.Failure.invalidPlan }
            for (id, entry) in value.entries {
                guard id == entry.threadID else { throw MultiAgentStepCheckpoint.Failure.invalidPlan }
                try Self.validate(entry)
            }
            state = value
        } catch { failure = "Saved step scheduling could not be read. Its file is preserved. \(error.localizedDescription)" }
    }

    func entry(for threadID: UUID) -> Entry? { failure == nil ? state.entries[threadID] : nil }

    func save(snapshot: MultiAgentStepCheckpoint.Snapshot?, goal: String, threadID: UUID, runID: UUID) throws {
        guard failure == nil else { throw RelayError.message(failure!) }
        var next = state
        if let snapshot {
            let entry = Entry(threadID: threadID, runID: runID, goal: goal, snapshot: snapshot)
            try Self.validate(entry)
            guard next.entries[threadID] != nil || next.entries.count < 60 else { throw MultiAgentStepCheckpoint.Failure.planBudget }
            next.entries[threadID] = entry
        } else { next.entries.removeValue(forKey: threadID) }
        try commit(next)
    }

    func remove(threadID: UUID) throws {
        guard failure == nil else { throw RelayError.message(failure!) }
        var next = state; next.entries.removeValue(forKey: threadID); try commit(next)
    }

    /// Invoke only from the app's explicit conversation/factory reset path.
    func resetForConversationReset() throws {
        try commit(State()); failure = nil
    }

    private func commit(_ next: State) throws {
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.maximumBytes else { throw MultiAgentStepCheckpoint.Failure.planBudget }
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try LocalPrivateFileWriter.write(data: data, to: url, maximumBytes: Self.maximumBytes)
        }
        state = next
    }

    private static func validate(_ entry: Entry) throws {
        guard entry.snapshot.version == 1,
              entry.snapshot.goalBytes == entry.goal.utf8.count,
              entry.snapshot.goalDigest == Data(SHA256.hash(data: Data(entry.goal.utf8))),
              entry.snapshot.configurationDigest.count == 32,
              !entry.snapshot.entries.isEmpty,
              entry.snapshot.cursor >= 0, entry.snapshot.cursor <= entry.snapshot.entries.count,
              try JSONEncoder().encode(entry).count <= MultiAgentStepCheckpoint.maximumRetainedPlanBytes * 2 else {
            throw MultiAgentStepCheckpoint.Failure.invalidPlan
        }
    }
}

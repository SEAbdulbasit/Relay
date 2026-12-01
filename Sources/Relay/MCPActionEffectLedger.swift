import CryptoKit
import Foundation
import Darwin

/// Write-ahead suppression of semantically identical remote effects. Only
/// fixed-size digests are durable: no credentials, text, account labels, tool
/// closures, approvals, or claim that an effect actually completed.
@MainActor final class MCPActionEffectLedger {
    nonisolated private struct State: Codable {
        var version = 1
        var attempted: Set<Data> = []
    }
    private var state = State()
    private(set) var failure: String?
    let url: URL?
    static let maximumEntries = 8_192
    static let maximumBytes = 1_024 * 1_024

    init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            state = try Self.read(url)
        } catch { failure = "The remote-action effect ledger could not be read. Its file is preserved; no new remote write is allowed. \(error.localizedDescription)" }
    }

    nonisolated static func notionCommentDigest(logicalTaskID: UUID, endpoint: URL,
        principal: CuratedMCPNotionActions.Principal, pageID: String, text: String) -> Data {
        let fields = ["notion-page-comment-v1", logicalTaskID.uuidString.lowercased(), endpoint.absoluteString,
            principal.workspaceID, principal.userID, principal.userType, pageID.lowercased(), text]
        return Data(SHA256.hash(data: MainAgentMCPTools.framed(fields.map { Data($0.utf8) })))
    }

    /// This must return before the actual tools/call send. A timeout, failed
    /// reply, Stop, reconnect, or app restart cannot make this digest reusable.
    func reserve(_ digest: Data) throws {
        guard digest.count == 32 else { throw MainAgentMCPTools.Failure.arguments }
        guard failure == nil else { throw RelayError.message(failure!) }
        let lockFD: Int32
        do { lockFD = try acquireLock() }
        catch { failure = "The remote-action effect guard is unavailable. No remote write was sent. \(error.localizedDescription)"; throw error }
        defer { if lockFD >= 0 { _ = flock(lockFD, LOCK_UN); _ = close(lockFD) } }
        do {
            // Another connector/process may have reserved since this object
            // opened. Reload under the same exclusive writer lock, then merge.
            var next = try url.map(Self.read) ?? state
            next.attempted.formUnion(state.attempted)
            state = next
            guard !next.attempted.contains(digest) else { throw MainAgentMCPTools.Failure.replay }
            guard next.attempted.count < Self.maximumEntries else { throw MainAgentMCPTools.Failure.limit }
            next.attempted.insert(digest)
            // Preserve the conservative in-memory burn even on an ambiguous
            // commit result. No HTTP write follows any persistence exception.
            state = next
            try write(next)
        }
        catch let error as MainAgentMCPTools.Failure { throw error }
        catch {
            failure = "The remote-action effect guard could not be saved. No remote write was sent. Repair local storage before starting a new reviewed action. \(error.localizedDescription)"
            throw error
        }
    }

    private static func read(_ url: URL) throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        let value = try JSONDecoder().decode(State.self, from: LocalStateFile.read(url, maximumBytes: Self.maximumBytes))
        guard value.version == 1, value.attempted.count <= maximumEntries,
              value.attempted.allSatisfy({ $0.count == 32 }) else { throw RelayError.message("Invalid remote effect guard data.") }
        return value
    }

    /// A held nonblocking file lock makes reload/merge/private replacement one
    /// writer transaction. Lock contention refuses before HTTP instead of
    /// blocking the main actor or discarding another writer's tombstones.
    private func acquireLock() throws -> Int32 {
        guard let url else { return -1 }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let path = url.appendingPathExtension("lock").path
        let descriptor = path.withCString { Darwin.open($0, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard descriptor >= 0 else { throw RelayError.message("The effect guard lock could not be opened.") }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_nlink == 1,
              fchmod(descriptor, mode_t(0o600)) == 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            throw RelayError.message("Another writer or an unsafe lock prevents reserving this remote effect.")
        }
        return descriptor
    }

    private func write(_ next: State) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try LocalPrivateFileWriter.write(data: JSONEncoder().encode(next), to: url, maximumBytes: Self.maximumBytes)
    }
}

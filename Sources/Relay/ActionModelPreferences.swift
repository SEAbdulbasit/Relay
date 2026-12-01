import Foundation
import Observation

/// An optional local specialist. The workspace selection remains the planner;
/// these preferences never select a remote provider or grant a tool permission.
@Observable @MainActor final class ActionModelPreferences {
    private struct Saved: Codable {
        let version: Int
        let enabled: Bool
        let model: ModelConfiguration?
    }
    private(set) var enabled = false
    private(set) var model: ModelConfiguration?
    private(set) var checkedModel: ModelConfiguration?
    private(set) var checking = false
    private(set) var status = "The workspace model handles planning and actions."
    private(set) var revision = UUID()
    @ObservationIgnored private let url: URL?
    @ObservationIgnored private var checkID: UUID?
    @ObservationIgnored var releaseRuntime: (() -> Void)?

    init(url: URL? = nil) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: LocalStateFile.read(url, maximumBytes: 16_384))
            guard saved.version == 1 else { throw RelayError.message("Unsupported action model settings.") }
            if let model = saved.model { try Self.validate(model) }
            model = saved.model; enabled = saved.enabled && model != nil
            status = "Check the selected action model for this session before using it."
        } catch {
            status = "Action model settings could not be loaded. Choose a local model again."
        }
    }

    var readyModel: ModelConfiguration? {
        enabled && checkedModel == model && !checking ? model : nil
    }

    func select(_ configuration: ModelConfiguration) {
        do {
            try Self.validate(configuration)
            try save(enabled: true, model: configuration)
            model = configuration; enabled = true; invalidate()
            releaseRuntime?()
            status = "Check this local model before using it for simple actions."
        } catch { status = error.localizedDescription }
    }

    func select(url: URL) {
        select(ModelConfiguration(modelPath: url.path, model: url.deletingPathExtension().lastPathComponent))
    }

    func setEnabled(_ value: Bool) {
        do {
            guard !value || model != nil else { throw RelayError.message("Choose a local action model first.") }
            try save(enabled: value, model: model)
            enabled = value; invalidate()
            if !value { releaseRuntime?() }
            status = value ? "Check this local model before using it for simple actions." : "The workspace model handles planning and actions."
        } catch {
            // A storage error can preserve the saved choice, but a revoked
            // session must immediately stop admitting proposals from it.
            if !value { invalidate(); releaseRuntime?() }
            status = error.localizedDescription
        }
    }

    func setComputeBackend(_ value: String) {
        guard var selected = model, selected.backend == .liteRTLM else { return }
        selected.computeBackend = value; select(selected)
    }

    func beginCheck() throws -> (UUID, ModelConfiguration) {
        guard enabled, !checking, let model else { throw RelayError.message("Choose and enable a local action model first.") }
        invalidate()
        do { try Self.validate(model) }
        catch { status = "Action model check failed: \(error.localizedDescription)"; throw error }
        let id = UUID(); checkID = id; checking = true; checkedModel = nil
        status = "Checking structured tool calls with a synthetic request…"
        return (id, model)
    }

    func finishCheck(_ id: UUID, model candidate: ModelConfiguration, error: (any Error)?) {
        guard checkID == id, model == candidate else { return }
        checking = false; checkID = nil; revision = UUID()
        checkedModel = error == nil ? candidate : nil
        status = error.map { "Action model check failed: \($0.localizedDescription)" }
            ?? "Ready for bounded actions. The workspace model handles complex tasks and result summaries."
    }

    func cancelCheck() {
        guard checking else { return }
        invalidate()
        status = "Action model check stopped. Check again before using the specialist."
    }

    func rejectDuplicateWorkspaceModel() {
        invalidate()
        releaseRuntime?()
        status = "The workspace already uses this model. Choose a different action model."
    }

    func resetForFactoryReset() throws {
        try save(enabled: false, model: nil)
        enabled = false; model = nil; invalidate()
        status = "The workspace model handles planning and actions."
    }

    private func invalidate() {
        revision = UUID(); checkedModel = nil; checking = false; checkID = nil
    }

    private func save(enabled: Bool, model: ModelConfiguration?) throws {
        guard let url else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try LocalPrivateFileWriter.write(data: JSONEncoder().encode(Saved(version: 1, enabled: enabled, model: model)),
            to: url, maximumBytes: 16_384)
    }

    static func validate(_ configuration: ModelConfiguration) throws {
        // Do not retain unrelated provider credentials/configuration in this file.
        guard configuration.openRouter == nil, configuration.customResponses == nil,
              configuration.claudeCLI == nil, configuration.codexCLI == nil else {
            throw RelayError.message("The action specialist must use a separate local model configuration.")
        }
        switch configuration.backend {
        case .liteRTLM: _ = try LocalModelClient.validatedModelURL(configuration)
        case .lmStudio:
            guard configuration.lmStudio?.selection != nil else { throw LMStudioFailure.invalidModel }
        default: throw RelayError.message("Choose an embedded .litertlm model or a loopback LM Studio model for actions.")
        }
    }
}

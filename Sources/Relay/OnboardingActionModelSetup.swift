import Darwin
import Foundation
import Observation

/// Optional provisioning is separate from the primary onboarding selection.
/// Only an explicit check selects/enables the specialist; downloading does not.
@Observable @MainActor final class OnboardingActionModelSetup {
    enum Phase: Equatable { case idle, downloading, verifying, prepared, checking, ready, cancelled, skipped, failed }
    private(set) var phase: Phase = .idle
    private(set) var status = "Optional. Keep the main model, or choose a separate local package."
    private(set) var errorMessage: String?
    private(set) var selectedManifest: ModelManifest?
    private(set) var computeBackend = "cpu"
    let manifests: [ModelManifest]
    let hardware: MacReadiness

    @ObservationIgnored private let preferences: ActionModelPreferences
    @ObservationIgnored private let downloads: [ModelDownload]
    @ObservationIgnored private let primary: () -> ModelConfiguration
    @ObservationIgnored private let canChange: () -> Bool
    @ObservationIgnored private let check: () async -> Void
    @ObservationIgnored private let cancelCheck: () -> Void
    @ObservationIgnored private var importedURL: URL?
    @ObservationIgnored private var retainedServer: ModelConfiguration?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var operationID: UUID?
    @ObservationIgnored private var activeDownload: ModelDownload?
    @ObservationIgnored private var ownedPreference: ModelConfiguration?
    // Sticky ownership also guards queued installedURL observations in the
    // primary onboarding view after optional setup is paused or skipped.
    @ObservationIgnored private var ownedDownloadNames = Set<String>()

    init(preferences: ActionModelPreferences, downloads: [ModelDownload],
         primary: @escaping () -> ModelConfiguration,
         canChange: @escaping () -> Bool = { true },
         check: @escaping () async -> Void,
         cancelCheck: @escaping () -> Void = {},
         hardware: MacReadiness = .current()) {
        self.preferences = preferences; self.downloads = downloads
        self.primary = primary; self.canChange = canChange
        self.check = check; self.cancelCheck = cancelCheck; self.hardware = hardware
        manifests = downloads.map(\.manifest)
        // E2B is the compact default when it is distinct from the primary.
        let ordered = downloads.sorted {
            ($0.manifest.filename == ModelManifest.gemma4E2B.filename ? 0 : 1)
                < ($1.manifest.filename == ModelManifest.gemma4E2B.filename ? 0 : 1)
        }
        let main = primary()
        selectedManifest = ordered.first { item in
            !ModelConfiguration(modelPath: item.destinationURL.path).isSameActionModel(as: main)
        }?.manifest
        _ = adoptCurrentSelection()
    }

    var download: ModelDownload? {
        guard let selectedManifest else { return nil }
        return downloads.first { $0.manifest == selectedManifest }
    }
    var isBusy: Bool { [.downloading, .verifying, .checking].contains(phase) }
    var isChecking: Bool { phase == .checking }
    /// Presentation must distinguish the checked role from a newly staged
    /// candidate, which does not replace that role until Check & use succeeds.
    var checkedActionModel: ModelConfiguration? {
        guard let model = preferences.readyModel, !model.isSameActionModel(as: primary()) else { return nil }
        return model
    }
    var progress: Double { download?.progress ?? (importedURL == nil ? 0 : 1) }
    var candidateAvailable: Bool {
        retainedServer != nil || importedURL.map { FileManager.default.fileExists(atPath: $0.path) } == true
            || download?.existingFileAvailable == true || download?.hasCurrentVerifiedInstallation == true
    }
    var hasCandidate: Bool { candidateAvailable }
    var isServerSelection: Bool { retainedServer != nil }
    var localServerSelection: LMStudioConfiguration? { retainedServer?.lmStudio }
    var canCheckSelected: Bool {
        guard !isBusy, canChange(), candidateAvailable, let candidate = candidateConfiguration,
              candidate.backend == .lmStudio || hardware.supported else { return false }
        return !candidate.isSameActionModel(as: primary())
    }
    var selectedPackageName: String? { importedURL?.lastPathComponent ?? selectedManifest?.displayName ?? retainedServer?.localModelDisplayName }

    func ownsDownload(_ manifest: ModelManifest) -> Bool { ownedDownloadNames.contains(manifest.filename) }

    func releaseDownloadOwnershipForPrimary(_ manifest: ModelManifest) {
        if activeDownload?.manifest == manifest || (isChecking && selectedManifest == manifest) {
            stopOwnedWork(disablePendingPreference: true)
            phase = .idle; status = "The main setup now owns this package transfer."
        }
        ownedDownloadNames.remove(manifest.filename)
    }

    func isPrimaryModel(_ manifest: ModelManifest) -> Bool {
        guard let item = downloads.first(where: { $0.manifest == manifest }) else { return false }
        return ModelConfiguration(modelPath: item.destinationURL.path).isSameActionModel(as: primary())
    }

    func select(manifest: ModelManifest) {
        guard canChange(), manifests.contains(manifest) else { return }
        stopOwnedWork(disablePendingPreference: true)
        selectedManifest = manifest; importedURL = nil; retainedServer = nil; errorMessage = nil
        if isPrimaryModel(manifest) {
            fail("Choose a different package. The main model already handles this role; changing CPU/GPU does not create a second model.")
        } else {
            phase = .idle
            status = "Download or check \(manifest.displayName). The main model stays selected."
        }
    }

    func importPackage(_ url: URL) {
        guard canChange() else { return }
        stopOwnedWork(disablePendingPreference: true)
        importedURL = nil; selectedManifest = nil; retainedServer = nil
        do {
            var candidate = ModelConfiguration(modelPath: url.path, computeBackend: computeBackend,
                model: url.deletingPathExtension().lastPathComponent)
            let canonical = try LocalModelClient.validatedModelURL(candidate)
            candidate.modelPath = canonical.path
            guard !candidate.isSameActionModel(as: primary()) else { throw SetupFailure.sameModel }
            _ = try Self.stamp(canonical)
            importedURL = canonical; selectedManifest = nil; phase = .prepared; errorMessage = nil
            status = "Selected \(canonical.lastPathComponent). Check & use will validate structured calls before enabling it."
        } catch { fail(error.localizedDescription) }
    }

    /// Stages an explicitly entered running local server. Like a package choice,
    /// it is not persisted or contacted until the normal Check & use action.
    func selectLocalServer(port: String, modelID: String) {
        guard canChange() else { return }
        stopOwnedWork(disablePendingPreference: true)
        importedURL = nil; selectedManifest = nil; retainedServer = nil
        do {
            let candidate = try ActionModelLocalServerSelection.configuration(port: port, modelID: modelID)
            guard !candidate.isSameActionModel(as: primary()) else { throw SetupFailure.sameModel }
            retainedServer = candidate; phase = .prepared; errorMessage = nil
            status = "Selected \(candidate.localModelDisplayName). Check & use will validate structured calls before enabling it."
        } catch { fail(error.localizedDescription) }
    }

    func setComputeBackend(_ value: String) {
        guard canChange(), ["cpu", "gpu"].contains(value), computeBackend != value else { return }
        stopOwnedWork(disablePendingPreference: true)
        computeBackend = value; phase = candidateAvailable ? .prepared : .idle; errorMessage = nil
        status = "Check this compute choice before using the separate model."
    }

    /// The only method allowed to start a network transfer. Completion merely
    /// prepares a checksum-verified package; it never selects either model.
    func startDownload() {
        guard !isBusy, canChange(), hardware.supported, let item = download else { return }
        guard !isPrimaryModel(item.manifest) else { fail(SetupFailure.sameModel.localizedDescription); return }
        guard !item.isBusy else { fail("This package is already being prepared by the main setup. Wait for it to finish."); return }
        let id = UUID(), main = primary()
        ownedDownloadNames.insert(item.manifest.filename)
        operationID = id; activeDownload = item; errorMessage = nil
        phase = item.existingFileAvailable ? .verifying : .downloading
        status = "Preparing optional \(item.manifest.displayName)…"
        item.start()
        operation = Task { [weak self] in
            await item.waitForCurrentOperation()
            guard let self else { return }
            defer { self.finishOperation(id) }
            do {
                try self.validateOperation(id, primary: main)
                guard item.hasCurrentVerifiedInstallation else { throw SetupFailure.package(item.errorMessage ?? item.status) }
                self.activeDownload = nil; self.phase = .prepared
                self.status = "Package verified. Check & use to enable the separate model; the main model is unchanged."
            } catch is CancellationError { self.cancelledIfCurrent(id) }
            catch { if self.operationID == id { self.fail(error.localizedDescription) } }
        }
    }

    /// Explicit verification and session capability check. Existing packages are
    /// hashed through the shared downloader; imported packages must pass the
    /// runtime check and remain the same regular file throughout that check.
    func checkSelected() async {
        guard !isBusy, canChange(), let initial = candidateConfiguration,
              initial.backend == .lmStudio || hardware.supported else { return }
        guard !initial.isSameActionModel(as: primary()) else { fail(SetupFailure.sameModel.localizedDescription); return }
        guard candidateAvailable else { fail("Choose a package or running local server before checking the separate model."); return }
        if let download, download.isBusy { fail("Wait for the current package transfer before checking it."); return }
        let id = UUID(), main = primary(), selected = selectedManifest, imported = importedURL, server = retainedServer
        operationID = id; phase = .verifying; errorMessage = nil
        status = server == nil ? "Checking the selected optional package…" : "Checking the selected local server model…"
        if let item = download { ownedDownloadNames.insert(item.manifest.filename); activeDownload = item }
        let pending = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishOperation(id) }
            do {
                if let selected {
                    guard let item = self.downloads.first(where: { $0.manifest == selected }) else { throw SetupFailure.selectionChanged }
                    if !item.hasCurrentVerifiedInstallation { await item.verifyExisting() }
                    try self.validateOperation(id, primary: main)
                    guard item.hasCurrentVerifiedInstallation else { throw SetupFailure.package(item.errorMessage ?? item.status) }
                } else if imported == nil && server == nil { throw SetupFailure.selectionChanged }
                self.activeDownload = nil
                try self.validateOperation(id, primary: main)
                guard let candidate = self.candidateConfiguration, !candidate.isSameActionModel(as: main) else { throw SetupFailure.sameModel }
                let url = candidate.backend == .liteRTLM ? try LocalModelClient.validatedModelURL(candidate) : nil
                let stamp: FileStamp?
                if let url { stamp = try Self.stamp(url) } else { stamp = nil }
                let beforeSelection = self.preferences.revision
                self.preferences.select(candidate)
                guard self.preferences.revision != beforeSelection, self.preferences.enabled,
                      self.preferences.model == candidate else { throw SetupFailure.package(self.preferences.status) }
                self.ownedPreference = candidate
                self.phase = .checking; self.status = "Checking structured calls with synthetic text; no actions are executed…"
                await self.check()
                try self.validateOperation(id, primary: main)
                if let url, try Self.stamp(url) != stamp { throw SetupFailure.package("The model file changed during its check. Check the current file again.") }
                if let item = self.download, !item.hasCurrentVerifiedInstallation { throw SetupFailure.package("The verified package changed. Check it again before use.") }
                guard self.preferences.readyModel == candidate else { throw SetupFailure.package(self.preferences.status) }
                self.phase = .ready; self.status = "Separate action model checked and enabled for this session. The main model stays selected."
                self.ownedPreference = nil
            } catch is CancellationError {
                if self.operationID == id { self.disableOwnedPreference(); self.cancelledIfCurrent(id) }
            } catch {
                if self.operationID == id { self.disableOwnedPreference(); self.fail(error.localizedDescription) }
            }
        }
        operation = pending
        await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
    }

    /// Explicit decline. Preserve downloads and the primary provider; disable
    /// the optional role through its normal preference/runtime lifecycle.
    func skip() {
        stopOwnedWork(disablePendingPreference: false)
        if preferences.enabled { preferences.setEnabled(false) }
        guard !preferences.enabled else { fail("The separate model could not be disabled. \(preferences.status)"); return }
        ownedPreference = nil
        phase = .skipped; errorMessage = nil; status = "Using the main model only. You can add a separate model later in Settings."
    }

    /// Leaving a successful setup keeps its checked role. Leaving unfinished
    /// work pauses only this helper's transfer/check and cannot activate later.
    func leave() {
        guard phase != .idle, phase != .skipped else { return }
        if phase == .ready {
            if let ready = preferences.readyModel, !ready.isSameActionModel(as: primary()) { return }
            phase = .idle; status = "Check a current, separate model before using this role."; return
        }
        stopOwnedWork(disablePendingPreference: true)
        phase = .cancelled; errorMessage = nil
        status = "Optional setup paused. Existing packages and the main model were kept."
    }

    func primarySelectionDidChange() {
        stopOwnedWork(disablePendingPreference: true)
        if let current = preferences.model, current.isSameActionModel(as: primary()), preferences.enabled {
            preferences.setEnabled(false)
            if preferences.enabled { fail("The duplicate action model could not be disabled. \(preferences.status)"); return }
        }
        if adoptCurrentSelection(), phase == .ready { return }
        if let selectedManifest, isPrimaryModel(selectedManifest) {
            self.selectedManifest = manifests.first { !isPrimaryModel($0) }
        }
        phase = .idle; errorMessage = nil
        status = "The main model changed. Check a different local model to use a separate role."
    }

    func waitForCurrentOperation() async { await operation?.value }

    private var candidateConfiguration: ModelConfiguration? {
        if let retainedServer { return retainedServer }
        if let importedURL { return ModelConfiguration(modelPath: importedURL.path, computeBackend: computeBackend,
            model: importedURL.deletingPathExtension().lastPathComponent) }
        guard let item = download else { return nil }
        return ModelConfiguration(modelPath: item.destinationURL.path, computeBackend: computeBackend, model: item.manifest.displayName)
    }

    private func validateOperation(_ id: UUID, primary expected: ModelConfiguration) throws {
        try Task.checkCancellation()
        guard operationID == id, primary() == expected, canChange() else { throw CancellationError() }
    }

    private func stopOwnedWork(disablePendingPreference: Bool) {
        let wasChecking = phase == .checking
        operationID = nil; operation?.cancel(); operation = nil
        activeDownload?.cancel(); activeDownload = nil
        if wasChecking { cancelCheck(); preferences.cancelCheck() }
        if disablePendingPreference { disableOwnedPreference() }
    }
    private func disableOwnedPreference() {
        if let ownedPreference, preferences.model == ownedPreference { preferences.setEnabled(false) }
        ownedPreference = nil
    }
    private func finishOperation(_ id: UUID) {
        if operationID == id { operationID = nil; operation = nil; activeDownload = nil }
    }
    private func cancelledIfCurrent(_ id: UUID) {
        guard operationID == id else { return }
        phase = .cancelled; errorMessage = nil; status = "Optional setup stopped. Check again when you are ready."
    }
    private func fail(_ text: String) { phase = .failed; errorMessage = text; status = text }

    @discardableResult private func adoptCurrentSelection() -> Bool {
        guard let current = preferences.model, !current.isSameActionModel(as: primary()) else { return false }
        if current.backend == .liteRTLM {
            computeBackend = current.computeBackend
            retainedServer = nil
            if let item = downloads.first(where: { ModelConfiguration(modelPath: $0.destinationURL.path).isSameActionModel(as: current) }) {
                selectedManifest = item.manifest; importedURL = nil
            } else {
                selectedManifest = nil; importedURL = URL(fileURLWithPath: current.modelPath)
            }
        } else if current.backend == .lmStudio {
            retainedServer = current; selectedManifest = nil; importedURL = nil
        } else { return false }
        errorMessage = nil
        if preferences.readyModel == current {
            phase = .ready; status = "\(current.localModelDisplayName) is already checked for the separate role in this session."
        } else {
            phase = .idle; status = "A separate model choice is saved. Check it before enabling this role for the session."
        }
        return true
    }

    nonisolated private struct FileStamp: Equatable, Sendable {
        let device: Int32, inode: UInt64, size: Int64
        let modifiedSeconds: Int64, modifiedNanoseconds: Int64
        let changedSeconds: Int64, changedNanoseconds: Int64
    }
    private static func stamp(_ url: URL) throws -> FileStamp {
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), value.st_size > 0 else {
            throw SetupFailure.package("Choose a readable, nonempty regular local model package.")
        }
        return FileStamp(device: value.st_dev, inode: value.st_ino, size: value.st_size,
            modifiedSeconds: Int64(value.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
            changedSeconds: Int64(value.st_ctimespec.tv_sec), changedNanoseconds: Int64(value.st_ctimespec.tv_nsec))
    }
    private enum SetupFailure: LocalizedError {
        case sameModel, selectionChanged, package(String)
        var errorDescription: String? {
            switch self {
            case .sameModel: "Choose a model different from the main model. A CPU/GPU change still uses the same package."
            case .selectionChanged: "The model choice changed. Choose the current package and check again."
            case .package(let text): text
            }
        }
    }
}

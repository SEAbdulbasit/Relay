import CryptoKit
import Foundation
import Testing
@testable import Relay

@MainActor @Suite(.serialized) struct OnboardingActionModelSetupTests {
    private let hardware = MacReadiness.evaluate(architecture: "arm64", osMajor: 15,
        memoryBytes: 16 * 1_073_741_824, freeBytes: 20_000_000_000)

    @Test func choosingOrSkippingNeverDownloadsOrCreatesAnOffPreferenceFile() async throws {
        let f = try Fixture(); defer { f.remove() }
        let setup = f.setup(hardware: hardware)
        #expect(setup.selectedManifest == f.small.manifest)
        #expect(!setup.candidateAvailable && !setup.canCheckSelected)
        setup.select(manifest: f.small.manifest)
        #expect(!f.small.isBusy && !f.large.isBusy && !f.preferences.enabled)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
        setup.skip(); setup.leave()
        #expect(setup.phase == .skipped)
        #expect(!FileManager.default.fileExists(atPath: f.preferencesURL.path))
        #expect(f.primary == f.originalPrimary && f.checks == 0)
    }

    @Test func explicitDownloadPreparesBytesWithoutActivatingThenExplicitCheckEnables() async throws {
        let f = try Fixture(); defer { f.remove() }
        ActionSetupDownloadProtocol.responses.set(Data("abc".utf8), for: f.small.manifest.sourceURL)
        let setup = f.setup(hardware: hardware)
        setup.startDownload()
        #expect(setup.ownsDownload(f.small.manifest))
        #expect(!f.preferences.enabled && f.preferences.model == nil)
        await setup.waitForCurrentOperation()
        #expect(setup.phase == .prepared && f.small.hasCurrentVerifiedInstallation)
        #expect(setup.progress == 1 && f.small.receivedBytes == f.small.totalBytes)
        #expect(ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
        #expect(try Data(contentsOf: f.small.destinationURL) == Data("abc".utf8))
        #expect(f.primary == f.originalPrimary && f.checks == 0 && f.preferences.model == nil)
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.checks == 1)
        #expect(f.preferences.readyModel?.modelPath == f.small.destinationURL.path)
        #expect(f.primary == f.originalPrimary)
        setup.leave()
        #expect(setup.phase == .ready && f.preferences.enabled)
        setup.skip()
        #expect(setup.phase == .skipped && f.preferences.readyModel == nil && !f.preferences.enabled)
    }

    @Test func bothBundledChoicesAreDistinctAlternativesAndSamePackageCannotBeChecked() async throws {
        let f = try Fixture(); defer { f.remove() }
        let setup = f.setup(hardware: hardware)
        #expect(setup.manifests == [f.small.manifest, f.large.manifest])
        #expect(setup.isPrimaryModel(f.large.manifest))
        setup.select(manifest: f.large.manifest)
        setup.startDownload(); await setup.checkSelected()
        #expect(setup.phase == .failed && f.checks == 0 && f.preferences.model == nil)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.large.manifest.sourceURL))
        f.primary = .init(modelPath: f.small.destinationURL.path)
        setup.primarySelectionDidChange()
        #expect(setup.selectedManifest == f.large.manifest)
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.preferences.readyModel?.modelPath == f.large.destinationURL.path)
        #expect(f.primary.modelPath == f.small.destinationURL.path)
    }

    @Test func corruptedExistingCatalogFileRefusesBeforeModelSelectionAndRetryRehashes() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abd".utf8).write(to: f.small.destinationURL)
        let setup = f.setup(hardware: hardware)
        await setup.checkSelected()
        #expect(setup.phase == .failed && f.checks == 0 && f.preferences.model == nil)
        #expect(f.small.verificationAttempts == 1)
        try Data("abc".utf8).write(to: f.small.destinationURL)
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.checks == 1 && f.small.verificationAttempts == 2)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
    }

    @Test func failedCapabilityCheckIsOffAndRetryUsesTheVerifiedPackage() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        f.failCheck = true
        let setup = f.setup(hardware: hardware)
        await setup.checkSelected()
        #expect(setup.phase == .failed && !f.preferences.enabled && f.preferences.readyModel == nil)
        #expect(f.primary == f.originalPrimary && f.small.verificationAttempts == 1)
        f.failCheck = false
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.checks == 2 && f.small.verificationAttempts == 1)
    }

    @Test func leaveCancelsAPendingCheckAndLateReadinessCannotEnableIt() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        var release: CheckedContinuation<Void, Never>?
        let setup = f.setup(hardware: hardware, checker: {
            let (id, model) = try! f.preferences.beginCheck()
            await withCheckedContinuation { release = $0 }
            f.preferences.finishCheck(id, model: model, error: nil)
        })
        let pending = Task { await setup.checkSelected() }
        try await until { release != nil }
        setup.leave()
        #expect(setup.phase == .cancelled && !f.preferences.enabled)
        release?.resume(); release = nil
        await pending.value
        #expect(setup.phase == .cancelled && f.preferences.readyModel == nil)
        #expect(f.primary == f.originalPrimary)
    }

    @Test func primaryOrOptionalSelectionChangesInvalidateTheOldCheck() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        var release: CheckedContinuation<Void, Never>?
        let setup = f.setup(hardware: hardware, checker: {
            let (id, model) = try! f.preferences.beginCheck()
            await withCheckedContinuation { release = $0 }
            f.preferences.finishCheck(id, model: model, error: nil)
        })
        let pending = Task { await setup.checkSelected() }
        try await until { release != nil }
        let changed = ModelConfiguration(backend: .lmStudio,
            lmStudio: try LMStudioConfiguration(endpoint: LMStudioEndpoint(), modelID: "new-main"))
        f.primary = changed
        setup.primarySelectionDidChange()
        setup.select(manifest: f.large.manifest)
        release?.resume(); release = nil
        await pending.value
        #expect(setup.selectedManifest == f.large.manifest && setup.phase == .idle)
        #expect(!f.preferences.enabled && f.preferences.readyModel == nil && f.primary == changed)
    }

    @Test func fileChangeDuringProbeCannotLeaveTheSpecialistEnabled() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        let setup = f.setup(hardware: hardware, checker: {
            let (id, model) = try! f.preferences.beginCheck()
            try! Data("xyz".utf8).write(to: f.small.destinationURL)
            f.preferences.finishCheck(id, model: model, error: nil)
        })
        await setup.checkSelected()
        #expect(setup.phase == .failed && !f.preferences.enabled && f.preferences.readyModel == nil)
        #expect(f.primary == f.originalPrimary)
    }

    @Test func badImportClearsThePriorCandidateAndPrimaryAliasesAreRejected() throws {
        let f = try Fixture(); defer { f.remove() }
        let setup = f.setup(hardware: hardware)
        let imported = f.root.appendingPathComponent("custom.litertlm")
        try Data("local imported fixture".utf8).write(to: imported)
        setup.importPackage(imported)
        #expect(setup.phase == .prepared && setup.canCheckSelected)
        setup.importPackage(f.root.appendingPathComponent("missing.litertlm"))
        #expect(setup.phase == .failed && !setup.candidateAvailable && !setup.canCheckSelected)
        let alias = f.root.appendingPathComponent("primary-alias.litertlm")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.large.destinationURL)
        setup.importPackage(alias)
        #expect(setup.phase == .failed && f.preferences.model == nil)
        #expect(f.primary == f.originalPrimary)
    }

    @Test func stickyDownloadOwnershipProtectsQueuedCallbacksUntilExplicitPrimaryTakeover() async throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        let setup = f.setup(hardware: hardware)
        setup.startDownload(); await setup.waitForCurrentOperation()
        setup.skip(); setup.leave()
        #expect(setup.phase == .skipped && setup.ownsDownload(f.small.manifest))
        #expect(f.primary == f.originalPrimary && f.small.hasCurrentVerifiedInstallation)
        setup.releaseDownloadOwnershipForPrimary(f.small.manifest)
        #expect(!setup.ownsDownload(f.small.manifest) && f.primary == f.originalPrimary)
    }

    @Test func reopeningRetainsDistinctCheckedReadinessAndDeclinePersistenceFailureIsVisible() throws {
        let f = try Fixture(); defer { f.remove() }
        try Data("abc".utf8).write(to: f.small.destinationURL)
        f.preferences.select(.init(modelPath: f.small.destinationURL.path))
        let (id, model) = try f.preferences.beginCheck()
        f.preferences.finishCheck(id, model: model, error: nil)
        let setup = f.setup(hardware: hardware)
        #expect(setup.phase == .ready)
        setup.leave(); setup.primarySelectionDidChange()
        #expect(setup.phase == .ready && f.preferences.readyModel == model)
        try FileManager.default.removeItem(at: f.preferencesURL)
        try FileManager.default.createDirectory(at: f.preferencesURL, withIntermediateDirectories: false)
        setup.skip()
        #expect(setup.phase == .failed && setup.errorMessage?.contains("could not be disabled") == true)
        #expect(f.preferences.enabled && f.preferences.readyModel == nil && f.primary == f.originalPrimary)
    }

    @Test func runningLoopbackChoiceUsesNormalSessionCheckWithoutDownloadingOrChangingPrimary() async throws {
        let f = try Fixture(); defer { f.remove() }
        let peer = OnboardingActionServerPeer()
        let router = FastActionModelRouter(preferences: f.preferences, server: LMStudioClient(transport: peer.transport))
        let setup = f.setup(hardware: hardware, checker: {
            f.checks += 1
            do { try await router.check() } catch { Issue.record(error) }
        })
        setup.selectLocalServer(port: " 9317 ", modelID: "synthetic-functiongemma")
        #expect(setup.phase == .prepared && setup.isServerSelection && setup.canCheckSelected)
        #expect(setup.selectedManifest == nil && setup.download == nil)
        #expect(setup.localServerSelection?.endpoint.host == .ipv4 && setup.localServerSelection?.endpoint.port == 9317)
        #expect(f.preferences.model == nil && f.checks == 0)
        #expect(await peer.requests.isEmpty)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.checks == 1)
        #expect(f.preferences.readyModel?.lmStudio == setup.localServerSelection)
        #expect(f.primary == f.originalPrimary)
        let requests = await peer.requests
        let request = try #require(requests.first)
        #expect(requests.count == 1 && request.url?.absoluteString == "http://127.0.0.1:9317/v1/chat/completions")
        let payload = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
        #expect(payload.object?["model"]?.string == "synthetic-functiongemma")
        setup.leave()
        #expect(setup.phase == .ready && f.preferences.enabled)
        setup.skip()
        #expect(setup.phase == .skipped && !f.preferences.enabled && f.preferences.readyModel == nil)
        let restored = ActionModelPreferences(url: f.preferencesURL)
        #expect(restored.model?.lmStudio == setup.localServerSelection && !restored.enabled && restored.readyModel == nil)
        #expect(f.primary == f.originalPrimary)
    }

    @Test func localServerSelectionRejectsInvalidInputsAndHonorsBusyAndDistinctModelRules() async throws {
        let f = try Fixture(); defer { f.remove() }
        var externallyBusy = true
        let setup = f.setup(hardware: hardware, canChange: { !externallyBusy })
        setup.selectLocalServer(port: "9317", modelID: "synthetic-functiongemma")
        await setup.checkSelected()
        #expect(!setup.isServerSelection && setup.selectedManifest == f.small.manifest && f.checks == 0)
        externallyBusy = false
        for port in ["", "0", "65536", "https://example.com", "127.0.0.1:9317"] {
            setup.selectLocalServer(port: port, modelID: "synthetic-functiongemma")
            #expect(setup.phase == .failed && !setup.hasCandidate && !setup.canCheckSelected)
        }
        setup.selectLocalServer(port: "9317", modelID: "   ")
        #expect(setup.phase == .failed && !setup.hasCandidate)
        let same = try ActionModelLocalServerSelection.configuration(port: "9317", modelID: "same-main-model")
        f.primary = same
        setup.selectLocalServer(port: "9317", modelID: "same-main-model")
        await setup.checkSelected()
        #expect(setup.phase == .failed && !setup.hasCandidate && f.checks == 0)
        #expect(f.primary == same && f.preferences.model == nil)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
    }

    @Test func embeddedHardwareRequirementDoesNotBlockCheckingRunningLoopbackModel() async throws {
        let f = try Fixture(); defer { f.remove() }
        let limited = MacReadiness.evaluate(architecture: "arm64", osMajor: 15,
            memoryBytes: 4 * 1_073_741_824, freeBytes: 20_000_000_000)
        try #require(!limited.supported)
        try Data("abc".utf8).write(to: f.small.destinationURL)
        let peer = OnboardingActionServerPeer()
        let router = FastActionModelRouter(preferences: f.preferences, server: LMStudioClient(transport: peer.transport))
        let setup = f.setup(hardware: limited, checker: {
            f.checks += 1
            do { try await router.check() } catch { Issue.record(error) }
        })
        #expect(!setup.canCheckSelected)
        setup.startDownload()
        await setup.checkSelected()
        #expect(f.checks == 0 && !setup.isBusy && f.preferences.model == nil)
        #expect(!ActionSetupDownloadProtocol.responses.started(f.small.manifest.sourceURL))
        setup.selectLocalServer(port: "9317", modelID: "synthetic-functiongemma")
        #expect(setup.phase == .prepared && setup.canCheckSelected)
        await setup.checkSelected()
        #expect(setup.phase == .ready && f.checks == 1 && f.preferences.readyModel?.backend == .lmStudio)
        #expect(await peer.requests.count == 1)
        #expect(f.primary == f.originalPrimary)
        setup.skip()
        #expect(!f.preferences.enabled && f.preferences.readyModel == nil)
    }

    @Test func skippingPendingLoopbackCheckCannotEnableItsLateResponse() async throws {
        let f = try Fixture(); defer { f.remove() }
        let peer = OnboardingActionServerPeer()
        await peer.hold()
        let router = FastActionModelRouter(preferences: f.preferences, server: LMStudioClient(transport: peer.transport))
        let setup = OnboardingActionModelSetup(preferences: f.preferences, downloads: [f.small, f.large],
            primary: { f.primary }, check: {
                do { try await router.check() } catch { /* Cancellation is expected after Skip. */ }
            }, cancelCheck: { router.invalidate(); f.preferences.cancelCheck() }, hardware: hardware)
        setup.selectLocalServer(port: "9317", modelID: "synthetic-functiongemma")
        let pending = Task { await setup.checkSelected() }
        do { try await awaitLMStudioCondition { await peer.requests.count == 1 } }
        catch { setup.skip(); await peer.release(); await pending.value; throw error }
        #expect(setup.isChecking)
        setup.skip()
        #expect(setup.phase == .skipped && !f.preferences.enabled && f.preferences.readyModel == nil)
        await peer.release()
        await pending.value
        #expect(setup.phase == .skipped && !f.preferences.enabled && f.preferences.readyModel == nil)
        #expect(f.primary == f.originalPrimary)
        #expect(await peer.requests.count == 1)
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() { try #require(ContinuousClock.now < end); try await Task.sleep(for: .milliseconds(2)) }
    }

    @MainActor private final class Fixture {
        let root: URL, preferencesURL: URL
        let preferences: ActionModelPreferences
        let small: ModelDownload, large: ModelDownload
        let originalPrimary: ModelConfiguration
        var primary: ModelConfiguration
        var checks = 0, failCheck = false
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-action-setup-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            preferencesURL = root.appendingPathComponent("action-preferences.json")
            preferences = ActionModelPreferences(url: preferencesURL)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ActionSetupDownloadProtocol.self]
            func manifest(_ original: ModelManifest) -> ModelManifest {
                ModelManifest(displayName: original.displayName, filename: original.filename,
                    sourceURL: URL(string: "https://onboarding-model.test/\(UUID().uuidString)/\(original.filename)")!,
                    size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            }
            small = ModelDownload(manifest: manifest(.gemma4E2B), directory: root, sessionConfiguration: configuration)
            large = ModelDownload(manifest: manifest(.gemma4E4B), directory: root, sessionConfiguration: configuration)
            try Data("abc".utf8).write(to: large.destinationURL)
            originalPrimary = .init(modelPath: large.destinationURL.path, computeBackend: "gpu", model: "Owned primary")
            primary = originalPrimary
        }
        func setup(hardware: MacReadiness, canChange: @escaping () -> Bool = { true },
                   checker: (() async -> Void)? = nil) -> OnboardingActionModelSetup {
            OnboardingActionModelSetup(preferences: preferences, downloads: [small, large], primary: { self.primary },
                canChange: canChange,
                check: checker ?? { self.checks += 1
                    do {
                        let (id, model) = try self.preferences.beginCheck()
                        self.preferences.finishCheck(id, model: model,
                            error: self.failCheck ? RelayError.message("Owned synthetic tool protocol failure") : nil)
                    } catch { Issue.record(error) }
                }, cancelCheck: { self.preferences.cancelCheck() }, hardware: hardware)
        }
        func remove() { small.cancel(); large.cancel(); try? FileManager.default.removeItem(at: root) }
    }
}

/// Inert OpenAI-compatible protocol peer. No socket, server process or model is
/// started: only the normal LMStudioClient check request/response path is used.
private actor OnboardingActionServerPeer {
    private(set) var requests: [URLRequest] = []
    private var held = false
    private var waiter: CheckedContinuation<Void, Never>?
    nonisolated var transport: LMStudioClient.Transport { .init(open: { [self] in try await open($0) }) }
    func hold() { held = true }
    func release() { held = false; waiter?.resume(); waiter = nil }
    private func open(_ request: URLRequest) async throws -> LMStudioClient.Response {
        requests.append(request)
        if held { await withCheckedContinuation { waiter = $0 } }
        let message: JSONValue = .object(["role": .string("assistant"), "content": .null,
            "tool_calls": .array([.object(["id": .string("synthetic-onboarding-call"), "type": .string("function"),
                "function": .object(["name": .string("list_apps"), "arguments": .string("{}")])])])])
        let value: JSONValue = .object(["choices": .array([.object([
            "index": .number(0), "finish_reason": .string("tool_calls"), "message": message])])])
        let data = try LMStudioWireCodec.jsonData(value)
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            continuation.yield(data); continuation.finish()
        }
        guard let url = request.url else { throw LMStudioFailure.invalidEndpoint }
        return LMStudioClient.Response(url: url, status: 200, contentType: "application/json", body: body, cancel: {})
    }
}

/// Foundation callbacks use their own queue. This fixture serves only synthetic
/// three-byte model data and never opens a network connection.
nonisolated private final class ActionSetupDownloadResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL: Data] = [:]
    private var requests = Set<URL>()
    func set(_ data: Data, for url: URL) { lock.withLock { values[url] = data; requests.remove(url) } }
    func started(_ url: URL) -> Bool { lock.withLock { requests.contains(url) } }
    func take(_ url: URL) -> Data? { lock.withLock { requests.insert(url); return values[url] } }
}
nonisolated private final class ActionSetupDownloadProtocol: URLProtocol, @unchecked Sendable {
    static let responses = ActionSetupDownloadResponses()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "onboarding-model.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let data = Self.responses.take(url),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(data.count), "Content-Type": "application/octet-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

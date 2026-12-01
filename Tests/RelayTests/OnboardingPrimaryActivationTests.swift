import Foundation
import Testing
@testable import Relay

@MainActor struct OnboardingPrimaryActivationTests {
    @Test(arguments: ["provider", "providerABA", "variant", "variantABA", "configuration", "configurationABA"])
    func aChangedChoiceCannotPublishAnEarlierChecksumActivation(_ change: String) async throws {
        let gate = VerificationGate()
        defer { gate.release() }
        let fixture = try Fixture(verify: { item in
            await gate.wait()
            await item.verifyExisting() // An intentionally late verification result.
        })
        defer { fixture.cleanup() }
        let pending = Task { await fixture.coordinator.activateModel(fixture.e2b.manifest, store: fixture.store) }
        try await awaitLMStudioCondition { gate.waiting }
        #expect(fixture.coordinator.isPreparingModel)
        let original = fixture.store.configuration
        switch change {
        case "provider": fixture.coordinator.selectedProvider = .lmStudio
        case "providerABA":
            fixture.coordinator.selectedProvider = .lmStudio
            fixture.coordinator.selectedProvider = .onDeviceGemma
        case "variant": fixture.coordinator.selectedGemmaVariant = fixture.e4b.manifest
        case "variantABA":
            fixture.coordinator.selectedGemmaVariant = fixture.e4b.manifest
            fixture.coordinator.selectedGemmaVariant = fixture.e2b.manifest
        default:
            fixture.store.configuration = .init(modelPath: fixture.directory.appendingPathComponent("new-import.litertlm").path)
            if change == "configurationABA" { fixture.store.configuration = original }
        }
        let current = fixture.store.configuration
        gate.release()
        await pending.value
        #expect(fixture.recorder.loads == 0)
        #expect(fixture.store.configuration == current)
        #expect(!fixture.coordinator.isPreparingModel)
        if change != "configuration" { #expect(current == original) }
    }

    @Test func cancellingChecksumWorkKeepsTheCurrentReadyPrimaryAndDoesNotLoadLate() async throws {
        let gate = VerificationGate()
        defer { gate.release() }
        let fixture = try Fixture(verify: { item in await gate.wait(); await item.verifyExisting() })
        defer { fixture.cleanup() }
        fixture.store.actionsReady = true
        let original = fixture.store.configuration
        let pending = Task { await fixture.coordinator.activateModel(fixture.e2b.manifest, store: fixture.store) }
        try await awaitLMStudioCondition { gate.waiting }
        fixture.coordinator.cancelPreparation(store: fixture.store)
        #expect(!fixture.coordinator.isPreparingModel && fixture.store.actionsReady)
        gate.release(); await pending.value
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == original)
        #expect(fixture.store.actionsReady)
    }

    @Test func cancellingTheAwaitingCallerAlsoRevokesItsChecksumActivation() async throws {
        let gate = VerificationGate()
        defer { gate.release() }
        let fixture = try Fixture(verify: { item in await gate.wait(); await item.verifyExisting() })
        defer { fixture.cleanup() }
        let original = fixture.store.configuration
        let pending = Task { await fixture.coordinator.activateModel(fixture.e2b.manifest, store: fixture.store) }
        try await awaitLMStudioCondition { gate.waiting }
        pending.cancel()
        try await awaitLMStudioCondition { !fixture.coordinator.isPreparingModel }
        gate.release(); await pending.value
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == original)
    }

    @Test func aLateCancelledLoadCannotClearTheNextCoordinatorsPreparationState() async throws {
        let old = VerificationGate(), current = VerificationGate(), recorder = LoadRecorder()
        defer { old.release(); current.release() }
        let fixture = try Fixture(recorder: recorder, prepare: { _ in
            if recorder.loads == 1 { await old.wait() } else { await current.wait() }
        })
        defer { fixture.cleanup() }
        let first = Task { await fixture.coordinator.loadModel(store: fixture.store) }
        try await awaitLMStudioCondition { old.waiting }
        fixture.coordinator.cancelPreparation(store: fixture.store)
        let second = Task { await fixture.coordinator.loadModel(store: fixture.store) }
        try await awaitLMStudioCondition { current.waiting }
        old.release(); await first.value
        #expect(fixture.coordinator.isPreparingModel)
        current.release(); await second.value
        #expect(!fixture.coordinator.isPreparingModel && recorder.loads == 2)
    }

    @Test func cancellingAnOldLoadDoesNotUnloadTheNewlySelectedPrimary() async throws {
        let gate = VerificationGate()
        defer { gate.release() }
        let fixture = try Fixture(prepare: { _ in await gate.wait() })
        defer { fixture.cleanup() }
        let pending = Task { await fixture.coordinator.loadModel(store: fixture.store) }
        try await awaitLMStudioCondition { gate.waiting }
        fixture.store.configuration = .init(modelPath: fixture.directory.appendingPathComponent("new-import.litertlm").path)
        fixture.store.actionsReady = true
        fixture.store.modelStatus = "New primary is ready"
        fixture.store.availableModels = ["new-primary"]
        fixture.coordinator.workspaceSelectionDidChange(store: fixture.store)
        #expect(!fixture.coordinator.isPreparingModel)
        #expect(fixture.store.actionsReady)
        #expect(fixture.store.modelStatus == "New primary is ready")
        #expect(fixture.store.availableModels == ["new-primary"])
        gate.release(); await pending.value
        #expect(fixture.store.actionsReady && fixture.store.modelStatus == "New primary is ready")
    }

    @Test(arguments: ["provider", "providerABA", "variant", "variantABA", "configuration", "configurationABA"])
    func latePrimaryDownloadCompletionCannotChooseAnObsoleteSelection(_ change: String) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = fixture.store.configuration
        fixture.coordinator.startModelDownload(fixture.e2b.manifest, store: fixture.store)
        switch change {
        case "provider": fixture.coordinator.selectedProvider = .lmStudio
        case "providerABA":
            fixture.coordinator.selectedProvider = .lmStudio
            fixture.coordinator.selectedProvider = .onDeviceGemma
        case "variant": fixture.coordinator.selectedGemmaVariant = fixture.e4b.manifest
        case "variantABA":
            fixture.coordinator.selectedGemmaVariant = fixture.e4b.manifest
            fixture.coordinator.selectedGemmaVariant = fixture.e2b.manifest
        default:
            fixture.store.configuration = .init(modelPath: fixture.directory.appendingPathComponent("new-import.litertlm").path)
            if change == "configurationABA" { fixture.store.configuration = original }
        }
        let current = fixture.store.configuration
        await fixture.e2b.waitForCurrentOperation()
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.e2b.hasCurrentVerifiedInstallation)
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == current)
        if change != "configuration" { #expect(current == original) }
    }

    @Test func theExplicitPrimaryDownloadStillActivatesAfterNavigatingToAnotherStep() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.coordinator.startModelDownload(fixture.e2b.manifest, store: fixture.store)
        fixture.coordinator.step = 2
        await fixture.e2b.waitForCurrentOperation()
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.recorder.loads == 1 && fixture.coordinator.step == 2)
        #expect(fixture.store.configuration.modelPath == fixture.e2b.destinationURL.path)
        #expect(fixture.store.actionsReady)
    }

    @Test func sharedOptionalPackageVerificationCannotActivateThePrimaryWithoutAnExplicitPrimaryIntent() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = fixture.store.configuration
        await fixture.e2b.verifyExisting()
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == original)
    }

    @Test func installedModelFallbackStillVerifiesAndLoadsTheOtherAvailablePackage() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try Data("bad".utf8).write(to: fixture.e2b.destinationURL)
        await fixture.coordinator.useInstalledModel(store: fixture.store)
        #expect(!fixture.e2b.hasCurrentVerifiedInstallation && fixture.e4b.hasCurrentVerifiedInstallation)
        #expect(fixture.recorder.loads == 1)
        #expect(fixture.store.configuration.modelPath == fixture.e4b.destinationURL.path)
        #expect(fixture.store.actionsReady)
    }

    @Test func overlappingDownloadsChooseOnlyTheLastExplicitPrimaryRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.coordinator.startModelDownload(fixture.e2b.manifest, store: fixture.store)
        fixture.coordinator.startModelDownload(fixture.e4b.manifest, store: fixture.store)
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        await fixture.e2b.waitForCurrentOperation()
        await fixture.e4b.waitForCurrentOperation()
        // Either package's completion observer may arrive first or last.
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.recorder.loads == 1)
        #expect(fixture.store.configuration.modelPath == fixture.e4b.destinationURL.path)
    }

    @Test func leavingSetupKeepsTheDownloadButRevokesItsAutomaticActivation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = fixture.store.configuration
        fixture.coordinator.startModelDownload(fixture.e2b.manifest, store: fixture.store)
        fixture.coordinator.leaveOnboarding(store: fixture.store)
        await fixture.e2b.waitForCurrentOperation()
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.e2b.hasCurrentVerifiedInstallation)
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == original)
    }

    @Test func completingAnotherDownloadDoesNotReplaceAnAlreadyReadyPrimaryOrReviveOnLaterEvents() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.store.actionsReady = true
        let original = fixture.store.configuration
        fixture.coordinator.startModelDownload(fixture.e2b.manifest, store: fixture.store)
        await fixture.e2b.waitForCurrentOperation()
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        fixture.store.actionsReady = false
        await fixture.coordinator.activateDownloadedModelIfCurrent(store: fixture.store)
        #expect(fixture.recorder.loads == 0 && fixture.store.configuration == original)
    }

    @MainActor private final class Fixture {
        let directory: URL
        let defaults: UserDefaults
        let suite: String
        let e2b: ModelDownload
        let e4b: ModelDownload
        let recorder: LoadRecorder
        let coordinator: OnboardingCoordinator
        let store: AssistantStore

        init(recorder: LoadRecorder = LoadRecorder(), verify: ((ModelDownload) async -> Void)? = nil,
             prepare: ((AssistantStore) async -> Void)? = nil) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-primary-activation-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            suite = "relay-primary-activation-" + UUID().uuidString
            defaults = try #require(UserDefaults(suiteName: suite))
            self.recorder = recorder
            func spec(_ name: String) -> ModelManifest {
                .init(displayName: name, filename: name, sourceURL: URL(string: "https://example.com/" + name)!, size: 3,
                    sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            }
            e2b = ModelDownload(manifest: spec(ModelManifest.gemma4E2B.filename), directory: directory)
            e4b = ModelDownload(manifest: spec(ModelManifest.gemma4E4B.filename), directory: directory)
            try Data("abc".utf8).write(to: e2b.destinationURL)
            try Data("abc".utf8).write(to: e4b.destinationURL)
            store = AssistantStore(persistenceURL: nil)
            store.configuration = .init(modelPath: directory.appendingPathComponent("original.litertlm").path)
            coordinator = OnboardingCoordinator(defaults: defaults,
                hardware: .evaluate(architecture: "arm64", osMajor: 15, memoryBytes: 32 * 1_073_741_824, freeBytes: 20_000_000_000),
                download: e2b, e4bDownload: e4b, prepare: { store in
                    recorder.loads += 1
                    if let prepare { await prepare(store) } else { store.actionsReady = true }
                }, verify: verify)
        }

        func cleanup() {
            coordinator.leaveOnboarding(store: store)
            e2b.cancel(); e4b.cancel()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor private final class LoadRecorder { var loads = 0 }
    @MainActor private final class VerificationGate {
        var waiting = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { waiting = true; continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
    }
}

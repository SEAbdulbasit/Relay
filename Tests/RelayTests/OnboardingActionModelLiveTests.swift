import Foundation
import Testing
@testable import Relay

@MainActor struct OnboardingActionModelLiveTests {
    // Both packages must already exist. The test only uses synthetic check
    // prompts and an in-memory Store and never requests a package download.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_ONBOARDING_E2B_DIR"] != nil
        && ProcessInfo.processInfo.environment["RELAY_ONBOARDING_PLANNER_PATH"] != nil), .timeLimit(.minutes(6)))
    func verifiedCatalogSpecialistCanBeCheckedAndSkippedWithReadyPlanner() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["RELAY_ONBOARDING_E2B_DIR"]), isDirectory: true)
        let plannerPath = try #require(environment["RELAY_ONBOARDING_PLANNER_PATH"])
        let store = AssistantStore(persistenceURL: nil)
        await store.waitForConversationTaskToSettle()
        let planner = ModelConfiguration(modelPath: plannerPath, computeBackend: "gpu", model: "Onboarding planner")
        store.configuration = planner
        defer { store.unloadModel() }
        await store.refreshModels()
        try #require(store.actionsReady && store.textModelIsLoaded, Comment(rawValue: store.modelStatus))

        let package = ModelDownload(manifest: .gemma4E2B, directory: directory)
        let setup = OnboardingActionModelSetup(preferences: store.actionModel, downloads: [package],
            primary: { store.configuration }, canChange: { !store.isRunning && !store.isPreparingModel },
            check: { await store.checkActionModel() }, cancelCheck: { store.cancelActionModelCheck() },
            hardware: .current())
        setup.select(manifest: package.manifest)
        setup.setComputeBackend("gpu")
        await setup.checkSelected()
        try #require(setup.phase == .ready, Comment(rawValue: setup.status))
        #expect(package.hasCurrentVerifiedInstallation)
        #expect(store.actionModel.readyModel?.modelPath == package.destinationURL.path)
        #expect(store.configuration == planner && store.textModelIsLoaded && store.actionsReady)
        setup.skip()
        #expect(!store.actionModel.enabled && store.actionModel.readyModel == nil)
        #expect(store.configuration == planner && store.textModelIsLoaded && store.actionsReady)
    }
}

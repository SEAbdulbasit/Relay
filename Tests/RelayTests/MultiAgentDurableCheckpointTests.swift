import Foundation
import Testing
@testable import Relay
@testable import RelayJournal

@MainActor @Suite struct MultiAgentDurableCheckpointTests {
    private let goal = "Create the owned fixture output once, then verify it."
    private func context(_ task: UUID) -> MultiAgentContinuation.Context {
        .init(logicalTaskID: task, configuration: .init(), scopeID: UUID(), sourceRevision: 0)
    }

    @Test(arguments: ["executorStarted", "possiblyDispatched", "ready"])
    func serializedSchedulingRestoresFreshScopeAndReconcilesBeforeAnyOldExecutor(_ stage: String) throws {
        let task = UUID(), original = context(task), checkpoint = MultiAgentStepCheckpoint(logicalTaskID: task)
        let lease = try checkpoint.begin(goal: goal, context: original)
        try checkpoint.install([PlanStep(role: .executor, title: "First owned effect"), PlanStep(role: .executor, title: "Second owned effect")], lease: lease, goalOnlyPlanner: true)
        try checkpoint.enterStep(at: 0, lease: lease)
        if stage == "possiblyDispatched" { try checkpoint.willDispatchExecutor(at: 0, lease: lease) }
        if stage == "ready" { try checkpoint.complete(at: 0, lease: lease) }
        let data = try JSONEncoder().encode(#require(try checkpoint.durableSnapshot()))
        let saved = try JSONDecoder().decode(MultiAgentStepCheckpoint.Snapshot.self, from: data)
        let fresh = context(task)
        #expect(fresh.scopeID != original.scopeID)
        let restored = try MultiAgentStepCheckpoint(restoring: saved, goal: goal, context: fresh)
        let resumed = try restored.begin(goal: goal, context: fresh)
        #expect(resumed.requiresReconciliation && resumed.isResume && resumed.startIndex == 0)
        #expect(resumed.entries?.map(\.token) == saved.entries.map(\.token))
        try restored.beginReconciliation(at: 0, lease: resumed)
        try restored.complete(at: 0, lease: resumed)
        #expect(try restored.begin(goal: goal, context: fresh).startIndex == 1)
        #expect(!String(decoding: data, as: UTF8.self).contains("scopeID"))
    }

    @Test func durableDispatchWriteAheadFailurePreventsExecutionUntilStorageOnlyRepair() throws {
        let task = UUID(), scope = context(task), checkpoint = MultiAgentStepCheckpoint(logicalTaskID: task)
        var fail = false, saves = 0, effects = 0
        checkpoint.persistSnapshot = { _ in saves += 1; if fail { throw CocoaError(.fileWriteOutOfSpace) } }
        let lease = try checkpoint.begin(goal: goal, context: scope)
        try checkpoint.install([PlanStep(role: .executor, title: "Owned effect")], lease: lease, goalOnlyPlanner: true)
        try checkpoint.enterStep(at: 0, lease: lease)
        fail = true
        do { try checkpoint.willDispatchExecutor(at: 0, lease: lease); effects += 1 }
        catch { #expect(error is CocoaError) }
        #expect(effects == 0 && saves == 3)
        #expect(throws: MultiAgentStepCheckpoint.Failure.durability) { try checkpoint.begin(goal: goal, context: scope) }
        fail = false; try checkpoint.retrySnapshotSave()
        let next = try checkpoint.begin(goal: goal, context: scope)
        #expect(next.requiresReconciliation && effects == 0 && saves == 4)
    }

    @Test func anExplicitDeclineSurvivesSerializationWithoutRestoringAnyApproval() throws {
        let task = UUID(), scope = context(task), checkpoint = MultiAgentStepCheckpoint(logicalTaskID: task)
        let lease = try checkpoint.begin(goal: goal, context: scope)
        try checkpoint.install([PlanStep(role: .executor, title: "Owned effect")], lease: lease, goalOnlyPlanner: true)
        try checkpoint.enterStep(at: 0, lease: lease); try checkpoint.decline(at: 0, lease: lease)
        let saved = try JSONDecoder().decode(MultiAgentStepCheckpoint.Snapshot.self,
            from: JSONEncoder().encode(#require(try checkpoint.durableSnapshot())))
        let fresh = context(task), restored = try MultiAgentStepCheckpoint(restoring: saved, goal: goal, context: fresh)
        let resumed = try restored.begin(goal: goal, context: fresh)
        #expect(resumed.declined && !resumed.requiresReconciliation)
        #expect(throws: MultiAgentStepCheckpoint.Failure.declined) { try restored.enterStep(at: 0, lease: resumed) }
        #expect(throws: MultiAgentStepCheckpoint.Failure.declined) { try restored.willDispatchExecutor(at: 0, lease: resumed) }
    }

    @Test func archiveRoundTripPreservesGoalOnlyPlanAndRefusesChangedGoalOrModel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("steps.json"), task = UUID(), thread = UUID(), scope = context(task)
        let checkpoint = MultiAgentStepCheckpoint(logicalTaskID: task)
        let lease = try checkpoint.begin(goal: goal, context: scope)
        try checkpoint.install([PlanStep(role: .executor, title: "Owned effect")], lease: lease, goalOnlyPlanner: true)
        try checkpoint.willDispatchExecutor(at: 0, lease: lease)
        let archive = MultiAgentCheckpointArchive(url: url)
        try archive.save(snapshot: checkpoint.durableSnapshot(), goal: goal, threadID: thread, runID: UUID())
        let restored = MultiAgentCheckpointArchive(url: url), entry = try #require(restored.entry(for: thread))
        #expect(restored.failure == nil && entry.goal == goal)
        #expect(throws: MultiAgentStepCheckpoint.Failure.invalidPlan) {
            try MultiAgentStepCheckpoint(restoring: entry.snapshot, goal: goal + " Also send it.", context: scope)
        }
        var configuration = scope.configuration; configuration.modelPath = "/changed/model"
        let changed = MultiAgentContinuation.Context(logicalTaskID: task, configuration: configuration, scopeID: UUID(), sourceRevision: 0)
        #expect(throws: MultiAgentStepCheckpoint.Failure.invalidPlan) {
            try MultiAgentStepCheckpoint(restoring: entry.snapshot, goal: goal, context: changed)
        }
        try restored.remove(threadID: thread)
        #expect(MultiAgentCheckpointArchive(url: url).entry(for: thread) == nil)
    }

    @Test func journalOwnsRecoveredPredecessorAndRejectsSteeringOrForgedGoal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = AssistantConversationHistory(stateURL: root.appendingPathComponent("state.json"))
        do {
            let task = UUID(), run = try AssistantConversationHistory.Run(logicalTaskID: task, cause: .newRequest)
            try history.stage(ChatMessage(role: "user", text: goal), run: run, grants: [])
            _ = try await history.flush()
            let checkpoint = MultiAgentStepCheckpoint(logicalTaskID: task), scope = context(task)
            let lease = try checkpoint.begin(goal: goal, context: scope)
            try checkpoint.install([PlanStep(role: .executor, title: "Owned effect")], lease: lease, goalOnlyPlanner: true)
            let entry = MultiAgentCheckpointArchive.Entry(threadID: UUID(), runID: run.taskID, goal: goal,
                snapshot: try #require(try checkpoint.durableSnapshot()))
            let actual = try await history.recoverSchedulingPredecessor(entry)
            #expect(actual.taskID == run.taskID && actual.attemptID == run.attemptID)
            let forged = MultiAgentCheckpointArchive.Entry(threadID: entry.threadID, runID: run.taskID, goal: goal + " forged", snapshot: entry.snapshot)
            await #expect(throws: MultiAgentStepCheckpoint.Failure.changedGoal) { try await history.recoverSchedulingPredecessor(forged) }
            let steering = try AssistantConversationHistory.Run(logicalTaskID: task, predecessor: run, cause: .steering)
            try history.stage(ChatMessage(role: "user", text: "Changed request"), run: steering, grants: [])
            _ = try await history.flush()
            await #expect(throws: MultiAgentStepCheckpoint.Failure.invalidPlan) { try await history.recoverSchedulingPredecessor(entry) }
            try await history.close()
        } catch { try? await history.close(); throw error }
    }
}

import CryptoKit
import Foundation

/// App-owned scheduling state. Durable snapshots retain no observations, tool
/// calls/results, accepted proposals, action closures, or old source validators.
/// A completed cursor is not proof that the user's goal is currently satisfied.
@MainActor final class MultiAgentStepCheckpoint {
    enum Failure: LocalizedError, Equatable {
        case wrongTask, changedGoal, changedContext, staleRun, historicalPlannerContext, planBudget, invalidPlan, declined, durability
        var errorDescription: String? {
            switch self {
            case .wrongTask, .staleRun: "This plan belongs to another task or an earlier run. No previous action was repeated."
            case .changedGoal: "The task instruction changed. Start a fresh task after reconciling earlier effects; the old plan will not be replayed."
            case .changedContext: "The model, grants, or original source scope changed. Start a fresh task; the prior plan cannot be continued safely."
            case .historicalPlannerContext: "The earlier plan depended on historical or omitted receipts. Its source binding cannot be restored safely; start a fresh task without replaying earlier effects."
            case .planBudget: "The entire original plan does not fit the bounded continuation cache. No partial plan or previous action will be replayed."
            case .invalidPlan: "The original plan cannot be restored safely. Inspect earlier effects before starting a fresh task."
            case .declined: "This step was explicitly declined. Continue cannot reoffer or dispatch its earlier action."
            case .durability: "The step checkpoint could not be saved. No further action can start until its storage is repaired."
            }
        }
    }
    struct Entry {
        /// App-owned identity: neither model IDs nor duplicate titles identify a step.
        let token: UUID
        let step: PlanStep
    }
    struct ProgressEntry {
        let token: UUID
        let attempts: Int
    }
    nonisolated struct Snapshot: Codable, Sendable {
        var version = 1
        let logicalTaskID: UUID
        let configurationDigest: Data
        let goalDigest: Data
        let goalBytes: Int
        let entries: [SavedEntry]
        let cursor: Int
        let stage: String
        nonisolated struct SavedEntry: Codable, Sendable {
            let token: UUID
            let step: PlanStep
            let attempts: Int
        }
    }
    struct Lease {
        fileprivate let owner: UUID
        fileprivate let run: UUID
        let entries: [Entry]?
        let startIndex: Int
        let requiresReconciliation: Bool
        let isResume: Bool
        let declined: Bool
    }
    private struct ContextKey: Equatable {
        let logicalTaskID: UUID
        let scopeID: UUID
        let sourceRevision: Int
        let configurationDigest: Data
        let configurationBytes: Int
        init(_ context: MultiAgentContinuation.Context) throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let configuration = try encoder.encode(context.configuration)
            logicalTaskID = context.logicalTaskID; scopeID = context.scopeID; sourceRevision = context.sourceRevision
            configurationBytes = configuration.count
            configurationDigest = Data(SHA256.hash(data: configuration))
        }
    }
    private struct Binding {
        let context: ContextKey
        let goalDigest: Data
        let goalBytes: Int
        init(context: MultiAgentContinuation.Context, goal: String) throws {
            self.context = try ContextKey(context)
            goalBytes = goal.utf8.count; goalDigest = Data(SHA256.hash(data: Data(goal.utf8)))
        }
        func validate(context other: MultiAgentContinuation.Context, goal otherGoal: String) throws {
            guard context.logicalTaskID == other.logicalTaskID else { throw Failure.wrongTask }
            let current = try ContextKey(other)
            guard context == current else { throw Failure.changedContext }
            guard goalBytes == otherGoal.utf8.count, goalDigest == Data(SHA256.hash(data: Data(otherGoal.utf8))) else { throw Failure.changedGoal }
        }
        var exceedsCacheBudget: Bool {
            goalBytes > MultiAgentStepCheckpoint.maximumRetainedPlanBytes - 512
                || context.configurationBytes > MultiAgentStepCheckpoint.maximumRetainedPlanBytes - 512 - min(goalBytes, MultiAgentStepCheckpoint.maximumRetainedPlanBytes - 512)
        }
    }
    private enum Stage: String, Equatable { case ready, readOnlyStarted, executorStarted, possiblyDispatched, reconciling, declinedBeforeDispatch, declinedAfterPossibleDispatch }
    private struct Record {
        let binding: Binding
        let entries: [Entry]
        var attempts: [Int]
        var cursor = 0
        var stage = Stage.ready
    }
    private enum State {
        case unstarted
        case planning(Binding)
        case cached(Record)
        case unavailable(Binding, Failure)
    }
    static let maximumRetainedPlanBytes = 32 * 1_024
    private let owner = UUID()
    private let logicalTaskID: UUID
    private var state = State.unstarted
    private var activeRun: UUID?
    private var invalidation: Failure?
    private var persistenceFailed = false
    private var pendingPersistence: Record?
    /// Synchronous write-ahead persistence. No action may pass willDispatch until
    /// the caller has durably saved this scheduling metadata.
    var persistSnapshot: ((Snapshot?) throws -> Void)?

    init(logicalTaskID: UUID) { self.logicalTaskID = logicalTaskID }

    /// Fresh scope/config validators come from the current invocation. Neither
    /// grants nor prior run/source closures can be reconstructed from a file.
    convenience init(restoring snapshot: Snapshot, goal: String, context: MultiAgentContinuation.Context) throws {
        self.init(logicalTaskID: context.logicalTaskID)
        let binding = try Binding(context: context, goal: goal)
        guard snapshot.version == 1, snapshot.logicalTaskID == context.logicalTaskID,
              snapshot.configurationDigest == binding.context.configurationDigest,
              snapshot.goalBytes == binding.goalBytes, snapshot.goalDigest == binding.goalDigest,
              !snapshot.entries.isEmpty, snapshot.cursor >= 0, snapshot.cursor <= snapshot.entries.count,
              Set(snapshot.entries.map(\.token)).count == snapshot.entries.count,
              snapshot.entries.allSatisfy({ $0.attempts >= 0 && $0.attempts < Int.max && !$0.step.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              let originalStage = Stage(rawValue: snapshot.stage),
              try JSONEncoder().encode(snapshot).count <= Self.maximumRetainedPlanBytes else { throw Failure.invalidPlan }
        var cursor = snapshot.cursor
        let declined = originalStage == .declinedBeforeDispatch || originalStage == .declinedAfterPossibleDispatch
        let stage: Stage
        if declined {
            stage = originalStage
        } else if originalStage == .ready, cursor > 0, cursor < snapshot.entries.count {
            // Recheck the last settled effect, then continue only the original
            // unstarted remainder. Earlier Executor requests never reappear.
            cursor -= 1; stage = .reconciling
        } else if originalStage == .ready, cursor == 0 {
            stage = .ready // No original step ever entered.
        } else {
            // A crash has weaker boundary information than same-process Stop.
            // Even executorStarted is read-only reconciliation after restore.
            stage = .reconciling
        }
        state = .cached(Record(binding: binding,
            entries: snapshot.entries.map { Entry(token: $0.token, step: PlanStep(id: $0.step.id, role: $0.step.role, title: $0.step.title)) },
            attempts: snapshot.entries.map(\.attempts), cursor: cursor, stage: stage))
    }

    func invalidateForSteering() {
        invalidation = .changedGoal; activeRun = nil
        do { try persistSnapshot?(nil) } catch { persistenceFailed = true }
    }

    private func snapshot(_ record: Record) -> Snapshot {
        Snapshot(logicalTaskID: logicalTaskID, configurationDigest: record.binding.context.configurationDigest,
            goalDigest: record.binding.goalDigest, goalBytes: record.binding.goalBytes,
            entries: record.entries.enumerated().map { Snapshot.SavedEntry(token: $0.element.token, step: $0.element.step, attempts: record.attempts[$0.offset]) },
            cursor: record.cursor, stage: record.stage.rawValue)
    }

    func durableSnapshot() throws -> Snapshot? {
        guard !persistenceFailed else { throw Failure.durability }
        guard invalidation == nil, case .cached(let record) = state else { return nil }
        return snapshot(record)
    }

    private func save(_ record: Record) throws {
        do { try persistSnapshot?(snapshot(record)); persistenceFailed = false; pendingPersistence = nil }
        catch { persistenceFailed = true; pendingPersistence = record; throw error }
    }

    /// Storage-only repair. No action, old approval or model invocation runs.
    func retrySnapshotSave() throws {
        guard persistenceFailed else { return }
        if let pendingPersistence {
            try save(pendingPersistence)
            state = .cached(pendingPersistence)
        } else {
            try persistSnapshot?(nil)
            persistenceFailed = false
        }
    }

    func begin(goal: String, context: MultiAgentContinuation.Context) throws -> Lease {
        guard !persistenceFailed else { throw Failure.durability }
        if let invalidation { throw invalidation }
        guard context.logicalTaskID == logicalTaskID else { throw Failure.wrongTask }
        let run = UUID()
        let result: Lease
        switch state {
        case .unstarted:
            let binding = try Binding(context: context, goal: goal)
            // A cache limit cannot become a new initial model/task limit. Keep
            // only bounded digests when the original goal/config is too large.
            state = binding.exceedsCacheBudget ? .unavailable(binding, .planBudget) : .planning(binding)
            result = Lease(owner: owner, run: run, entries: nil, startIndex: 0, requiresReconciliation: false, isResume: false, declined: false)
        case .planning(let binding):
            try binding.validate(context: context, goal: goal)
            // No accepted plan/action existed yet; a newly scoped Planner is safe.
            result = Lease(owner: owner, run: run, entries: nil, startIndex: 0, requiresReconciliation: false, isResume: true, declined: false)
        case .cached(let record):
            try record.binding.validate(context: context, goal: goal)
            guard !record.entries.isEmpty, record.cursor <= record.entries.count else { throw Failure.invalidPlan }
            let finished = record.cursor == record.entries.count
            let interruptedExecutor = record.stage == .possiblyDispatched || record.stage == .reconciling || record.stage == .declinedAfterPossibleDispatch
            let declined = record.stage == .declinedBeforeDispatch || record.stage == .declinedAfterPossibleDispatch
            result = Lease(owner: owner, run: run, entries: record.entries,
                startIndex: finished ? record.entries.count - 1 : record.cursor,
                requiresReconciliation: finished || interruptedExecutor, isResume: true, declined: declined)
        case .unavailable(let binding, let failure):
            try binding.validate(context: context, goal: goal)
            throw failure
        }
        activeRun = run
        return result
    }

    /// Whole plan only, admitted solely from a user-goal-only initial Planner
    /// context. Byte admission is a cache limit, never a turn/action-count cap.
    func install(_ steps: [PlanStep], lease: Lease, goalOnlyPlanner: Bool) throws {
        try validate(lease)
        if case .unavailable(_, .planBudget) = state { return } // Initial execution remains available.
        guard case .planning(let binding) = state else { throw Failure.staleRun }
        guard goalOnlyPlanner else { state = .unavailable(binding, .historicalPlannerContext); return }
        guard !steps.isEmpty, steps.allSatisfy({ !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            state = .unavailable(binding, .invalidPlan); return
        }
        let original = steps.map { PlanStep(id: $0.id, role: $0.role, title: $0.title) }
        let encoded = try JSONEncoder().encode(original)
        let (entryCost, multiplyOverflow) = original.count.multipliedReportingOverflow(by: 64)
        let (payloadCost, addOverflow) = encoded.count.addingReportingOverflow(entryCost)
        let (goalCost, goalOverflow) = payloadCost.addingReportingOverflow(binding.goalBytes)
        let (total, totalOverflow) = goalCost.addingReportingOverflow(binding.context.configurationBytes)
        guard !multiplyOverflow, !addOverflow, !goalOverflow, !totalOverflow,
              total <= Self.maximumRetainedPlanBytes - 512 else { state = .unavailable(binding, .planBudget); return }
        let record = Record(binding: binding, entries: original.map { Entry(token: UUID(), step: $0) }, attempts: Array(repeating: 0, count: original.count))
        guard try JSONEncoder().encode(snapshot(record)).count <= Self.maximumRetainedPlanBytes else {
            state = .unavailable(binding, .planBudget); return
        }
        try save(record)
        state = .cached(record)
    }

    /// Presentation-only identity/counters. A cursor is not renewed outcome proof.
    func progressEntries(for lease: Lease) throws -> [ProgressEntry]? {
        try validate(lease)
        guard case .cached(let record) = state else { return nil }
        return record.entries.enumerated().map { ProgressEntry(token: $0.element.token, attempts: record.attempts[$0.offset]) }
    }

    func enterStep(at index: Int, lease: Lease) throws {
        try change(index: index, lease: lease) { record in
            guard record.stage != .declinedBeforeDispatch, record.stage != .declinedAfterPossibleDispatch else { throw Failure.declined }
            record.attempts[index] += 1
            record.stage = record.entries[index].step.role == .executor ? .executorStarted : .readOnlyStarted
        }
    }
    /// Set before the actual dispatch wrapper, including its durable-intent wait.
    /// Any failure leaves this step reconciliation-only, even if no effect occurred.
    func willDispatchExecutor(at index: Int, lease: Lease) throws {
        try change(index: index, lease: lease) { record in
            guard record.entries[index].step.role == .executor else { throw Failure.invalidPlan }
            guard record.stage != .declinedBeforeDispatch, record.stage != .declinedAfterPossibleDispatch else { throw Failure.declined }
            record.stage = .possiblyDispatched
        }
    }
    func decline(at index: Int, lease: Lease) throws {
        try change(index: index, lease: lease) { record in
            let possible = record.stage == .possiblyDispatched || record.stage == .reconciling || record.stage == .declinedAfterPossibleDispatch
            record.stage = possible ? .declinedAfterPossibleDispatch : .declinedBeforeDispatch
        }
    }
    func beginReconciliation(at index: Int, lease: Lease) throws {
        try change(index: index, lease: lease) { record in
            record.attempts[index] += 1
            if record.stage != .declinedBeforeDispatch, record.stage != .declinedAfterPossibleDispatch { record.stage = .reconciling }
        }
    }
    func complete(at index: Int, lease: Lease) throws {
        try change(index: index, lease: lease) { record in
            guard record.stage != .declinedBeforeDispatch, record.stage != .declinedAfterPossibleDispatch else { throw Failure.declined }
            // Rechecking the last already-settled step never rewinds the cursor.
            if index == record.cursor { record.cursor += 1 }
            record.stage = .ready
        }
    }
    func validate(_ lease: Lease) throws {
        guard !persistenceFailed else { throw Failure.durability }
        if let invalidation { throw invalidation }
        guard lease.owner == owner, lease.run == activeRun else { throw Failure.staleRun }
    }
    private func change(index: Int, lease: Lease, _ body: (inout Record) throws -> Void) throws {
        try validate(lease)
        if case .unavailable = state { return } // The initial run may finish; reuse remains forbidden.
        guard case .cached(var record) = state, record.entries.indices.contains(index),
              index == record.cursor || (record.cursor == record.entries.count && index == record.entries.count - 1 && lease.requiresReconciliation) else {
            throw Failure.invalidPlan
        }
        try body(&record)
        try save(record)
        state = .cached(record)
    }
}

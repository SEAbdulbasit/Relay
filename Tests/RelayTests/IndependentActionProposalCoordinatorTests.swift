import Foundation
import Testing
@testable import Relay

@MainActor struct IndependentActionProposalCoordinatorTests {
    @MainActor private final class Gate {
        var entered = Set<Int>()
        var finished: [Int] = []
        private var bothEntered: CheckedContinuation<Void, Never>?
        private var specialistFinished: CheckedContinuation<Void, Never>?
        func enter(_ index: Int) async {
            entered.insert(index)
            if entered.count == 2 { bothEntered?.resume(); bothEntered = nil }
            else { await withCheckedContinuation { bothEntered = $0 } }
        }
        func awaitSpecialist() async {
            if finished.contains(1) { return }
            await withCheckedContinuation { specialistFinished = $0 }
        }
        func finish(_ index: Int) {
            finished.append(index)
            if index == 1 { specialistFinished?.resume(); specialistFinished = nil }
        }
    }
    @MainActor private final class HeldBranch {
        private var started = false
        private var awaitingStart: CheckedContinuation<Void, Never>?
        private var held: CheckedContinuation<Void, Never>?
        func waitForStart() async {
            if started { return }
            await withCheckedContinuation { awaitingStart = $0 }
        }
        func enterAndHold() async {
            started = true; awaitingStart?.resume(); awaitingStart = nil
            await withCheckedContinuation { held = $0 }
        }
        func release() { held?.resume(); held = nil }
    }
    @MainActor private final class Authority { var current = true; var checks = 0; var returned = false; var modelStarts = Set<Int>() }
    private enum Failure: Error, Equatable { case provider, sourceRevoked }
    private func plan() throws -> IndependentActionPlan {
        try #require(IndependentActionPlan.make(messages: [.init(role: "user", content: "Calculate 7 + 3 and calculate 9 * 2")],
                                               available: MacTools.definitions, grants: []))
    }
    private func reply(_ lane: IndependentActionPlan.Lane) -> ModelReply {
        var call = lane.expectedCall; call.id = "same-provider-id"
        return .init(content: "Model narration is not execution evidence.", toolCalls: [call])
    }

    @Test func bothActualProposalCallbacksEnterBeforeEitherFinishesAndMergeInUserOrder() async throws {
        let plan = try plan(), gate = Gate()
        let first = reply(plan.lanes[0]), second = reply(plan.lanes[1])
        let proposed = try await IndependentActionProposalCoordinator.propose(plan: plan, primary: {
            await gate.enter(0); await gate.awaitSpecialist(); gate.finish(0); return first
        }, specialist: {
            await gate.enter(1); gate.finish(1); return second
        })
        let result = try #require(proposed)
        #expect(gate.entered == [0, 1] && gate.finished == [1, 0])
        #expect(result.toolCalls.map(\.id) == plan.lanes.map(\.expectedCall.id))
        #expect(result.toolCalls.map(\.arguments) == plan.lanes.map(\.expectedCall.arguments))
        #expect(result.content.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func recoverableFailureCancelsButStillWaitsForTheOtherPhysicalCallbackToSettle() async throws {
        let plan = try plan(), held = HeldBranch(), authority = Authority()
        let second = reply(plan.lanes[1])
        let cancellation = AsyncStream<Void>.makeStream()
        let operation = Task {
            let result = try await IndependentActionProposalCoordinator.propose(plan: plan, primary: {
                await held.waitForStart(); throw Failure.provider
            }, specialist: {
                await withTaskCancellationHandler {
                    await held.enterAndHold()
                } onCancel: { cancellation.continuation.yield(()) }
                return second
            }, authorize: { authority.checks += 1 })
            authority.returned = true
            return result
        }
        defer { held.release(); operation.cancel(); cancellation.continuation.finish() }
        var events = cancellation.stream.makeAsyncIterator()
        let cancelled: Void? = await events.next()
        #expect(cancelled != nil && !authority.returned)
        held.release()
        #expect(try await operation.value == nil)
        #expect(authority.returned && authority.checks >= 2)
    }

    @Test func sourceRevocationAfterBothProposalsCannotBeDowngradedToAPlannerFallback() async throws {
        let plan = try plan(), gate = Gate(), authority = Authority()
        let first = reply(plan.lanes[0]), second = reply(plan.lanes[1])
        await #expect(throws: Failure.sourceRevoked) {
            try await IndependentActionProposalCoordinator.propose(plan: plan, primary: {
                await gate.enter(0); await gate.awaitSpecialist(); return first
            }, specialist: {
                await gate.enter(1); authority.current = false; gate.finish(1); return second
            }, authorize: {
                authority.checks += 1
                guard authority.current else { throw Failure.sourceRevoked }
            })
        }
        #expect(gate.entered == [0, 1] && authority.checks >= 2)
    }

    @Test func incorrectRealProposalProducesNoPartialAcceptedReply() async throws {
        let plan = try plan(), first = reply(plan.lanes[0])
        var changed = reply(plan.lanes[1]); changed.toolCalls[0].arguments = ["expression": .string("900 * 2")]
        let second = changed
        let result = try await IndependentActionProposalCoordinator.propose(plan: plan, primary: { first }, specialist: { second })
        #expect(result == nil)
    }

    @Test func sourceRevokedBetweenGroupAdmissionAndModelAdmissionSendsNeitherRequest() async throws {
        let plan = try plan(), authority = Authority()
        let first = reply(plan.lanes[0]), second = reply(plan.lanes[1])
        await #expect(throws: Failure.sourceRevoked) {
            try await IndependentActionProposalCoordinator.propose(plan: plan, primary: {
                authority.modelStarts.insert(0); return first
            }, specialist: {
                authority.modelStarts.insert(1); return second
            }, authorize: {
                authority.checks += 1
                guard authority.checks == 1 else { throw Failure.sourceRevoked }
            })
        }
        #expect(authority.modelStarts.isEmpty && authority.checks >= 2)
    }
}

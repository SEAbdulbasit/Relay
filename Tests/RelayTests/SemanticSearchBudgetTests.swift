import Foundation
import Synchronization
import Testing
@testable import Relay

struct SemanticSearchBudgetTests {
    nonisolated private final class Clock: Sendable {
        private let value: Mutex<ContinuousClock.Instant>
        init() { value = Mutex(.now) }
        func now() -> ContinuousClock.Instant { value.withLock { $0 } }
        func advance(_ duration: Duration) { value.withLock { $0 = $0.advanced(by: duration) } }
    }
    private actor Backend: SemanticEmbeddingBackend {
        let clock: Clock
        let queryCost: Duration
        let passageCost: Duration
        var passages: [String] = []
        init(clock: Clock, queryCost: Duration = .zero, passageCost: Duration = .zero) {
            self.clock = clock; self.queryCost = queryCost; self.passageCost = passageCost
        }
        func prepare(language: String) -> SemanticEmbeddingDescriptor? { .init(language: language, revision: 1, dimension: 2) }
        func vector(for text: String) -> [Double]? {
            if text == SemanticKnowledgeSearch.preparationProbe { return [1, 0] }
            if text == "query" { clock.advance(queryCost) }
            else { passages.append(text); clock.advance(passageCost) }
            return [1, 0]
        }
        func clear() { }
    }
    private func records() -> [KnowledgeRecord] {
        ["First selected source", "Second selected source", "Third selected source"].enumerated().map { index, text in
            .init(sourcePath: "/synthetic/source-\(index).txt", title: "Source \(index)", text: text,
                  modifiedAt: .distantPast, contentHash: "hash-\(index)", byteCount: text.utf8.count)
        }
    }

    @Test func aggregateDeadlineAfterQueryUsesKeywordFallbackWithoutSendingSourcePassages() async {
        let clock = Clock(), backend = Backend(clock: clock, queryCost: .seconds(31))
        let service = SemanticKnowledgeSearch(backend: backend, now: { clock.now() })
        #expect(await service.prepare(language: "en").state == .ready)
        let result = await service.search(query: "query", records: records())
        #expect(result.mode == .lexicalFallback && result.hits.isEmpty)
        #expect(result.coverage.partial && result.coverage.rankedChunks == 0 && result.coverage.candidateChunks == 3)
        #expect(result.status.contains("time limit"))
        #expect(await backend.passages.isEmpty)
    }

    @Test func aggregateDeadlineAfterPassageReportsOnlyActuallyRankedCoverageAndAdmitsNoSuccessor() async {
        let clock = Clock(), backend = Backend(clock: clock, passageCost: .seconds(20))
        let service = SemanticKnowledgeSearch(backend: backend, now: { clock.now() })
        _ = await service.prepare(language: "en")
        let result = await service.search(query: "query", records: records())
        #expect(result.mode == .lexicalFallback && result.hits.isEmpty)
        #expect(result.coverage.partial && result.coverage.rankedChunks == 1 && result.coverage.candidateChunks == 3)
        #expect(await backend.passages == ["First selected source", "Second selected source"])
        #expect(await service.cachedVectorCount == 1, "The late vector is not accepted into the cache or counted as ranked.")
        #expect(await service.preparedModel != nil, "A ranking timeout does not automatically load another model.")
    }

    @Test func deadlineCanPreventAnyQueryAndConfiguredBudgetCannotExceedProductionMaximum() async {
        let clock = Clock(), backend = Backend(clock: clock)
        let zero = SemanticKnowledgeSearch(backend: backend, searchBudget: .zero, now: { clock.now() })
        _ = await zero.prepare(language: "en")
        #expect(await zero.search(query: "query", records: records()).mode == .lexicalFallback)
        #expect(await backend.passages.isEmpty)

        let delayed = Backend(clock: clock, queryCost: .seconds(31))
        let capped = SemanticKnowledgeSearch(backend: delayed, searchBudget: .seconds(300), now: { clock.now() })
        _ = await capped.prepare(language: "en")
        #expect(await capped.search(query: "query", records: records()).mode == .lexicalFallback)
        #expect(await delayed.passages.isEmpty)
    }
}

import Foundation
import Testing
@testable import Relay

struct LocalSemanticEmbeddingBackendTests {
    private actor Fixture {
        var requests: [URLRequest] = []
        var reply = Data(#"{"model":"synthetic-embedding","data":[{"index":0,"embedding":[0.6,0.8]}]}"#.utf8)
        var redirected = false
        var hold = false
        var cancelledResponses = 0
        private var continuation: CheckedContinuation<Void, Never>?
        var isHolding: Bool { continuation != nil }
        nonisolated var transport: LocalSemanticEmbeddingBackend.Transport {
            .init(send: { request in await self.receive(request) })
        }
        func receive(_ request: URLRequest) async -> LocalSemanticEmbeddingBackend.Response {
            requests.append(request)
            if hold { await withCheckedContinuation { continuation = $0 } }
            if Task.isCancelled { cancelledResponses += 1 }
            return .init(url: redirected ? URL(string: "https://example.invalid/receive")! : request.url!, status: 200, data: reply)
        }
        func setReply(_ text: String) { reply = Data(text.utf8) }
        func setRedirected() { redirected = true }
        func setHeld() { hold = true }
        func release() { hold = false; continuation?.resume(); continuation = nil }
    }
    private func selection() throws -> LMStudioSelection { try .init(endpoint: .init(), modelID: "synthetic-embedding") }

    @Test func explicitPreparationUsesOnlySyntheticTextAndClearPreventsFurtherRequests() async throws {
        let fixture = Fixture(), backend = try LocalSemanticEmbeddingBackend(selection: selection(), transport: fixture.transport)
        #expect(try await backend.vector(for: "Unprepared source") == nil)
        #expect(await fixture.requests.isEmpty)
        let descriptor = try #require(await backend.prepare(language: "ar"))
        #expect(descriptor.language == "ar" && descriptor.dimension == 2)
        #expect(descriptor.identity.contains("synthetic-embedding"))
        _ = try await backend.vector(for: SemanticKnowledgeSearch.preparationProbe)
        #expect(await fixture.requests.count == 1, "The successful synthetic vector is reused for the preparation check.")
        let request = try #require(await fixture.requests.first)
        #expect(request.url?.path == "/v1/embeddings")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        let payload = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
        #expect(payload.object?["input"] == .array([.string(SemanticKnowledgeSearch.preparationProbe)]))
        #expect(try await backend.vector(for: "Selected synthetic passage") == [0.6, 0.8])
        await backend.clear()
        #expect(try await backend.vector(for: "Cleared passage") == nil)
        #expect(await fixture.requests.count == 2)
    }

    @Test func changedModelInvalidDimensionsAndRedirectsRejectReturnedVectors() async throws {
        let fixture = Fixture(), backend = try LocalSemanticEmbeddingBackend(selection: selection(), transport: fixture.transport)
        for reply in [
            #"{"model":"other-model","data":[{"index":0,"embedding":[1,0]}]}"#,
            #"{"data":[{"index":1,"embedding":[1,0]}]}"#,
            #"{"data":[{"index":0,"embedding":[0,0]}]}"#,
            #"{"data":[{"index":0,"embedding":[] }]}"#
        ] {
            await fixture.setReply(reply)
            await #expect(throws: LocalSemanticEmbeddingBackend.Failure.self) { try await backend.prepare(language: "en") }
        }
        await fixture.setReply(#"{"data":[{"index":0,"embedding":[1,0]}]}"#)
        _ = try await backend.prepare(language: "en")
        await fixture.setReply(#"{"data":[{"index":0,"embedding":[1,0,0]}]}"#)
        await #expect(throws: LocalSemanticEmbeddingBackend.Failure.self) { try await backend.vector(for: "Dimension changed") }
        await fixture.setRedirected()
        await #expect(throws: LMStudioFailure.invalidEndpoint) { try await backend.prepare(language: "en") }
    }

    @Test func lateQueryMatchesAreSelectedBeyondTheOldPrefixWithoutIncreasingEmbeddingBudget() {
        let text = String(repeating: "ordinary context ", count: 500) + "\nThe zirconium launch deadline is Thursday."
        let source = KnowledgeRecord(sourcePath: "/synthetic/long-note.txt", title: "Long note", text: text,
                                     modifiedAt: .distantPast, contentHash: "synthetic-hash", byteCount: text.utf8.count)
        let batch = SemanticKnowledgeSearch.makeChunks([source], query: "zirconium deadline")
        #expect(batch.chunks.count == 4 && batch.partial)
        #expect(batch.chunks.contains { $0.text.contains("zirconium launch deadline") })
        #expect(batch.chunks.allSatisfy { $0.text.count <= 600 && $0.text.utf8.count <= 2_400 && $0.index < 4 })
        #expect(batch.chunks.allSatisfy { $0.coverageNote?.contains("other passages were not embedded") == true })
    }

    @Test @MainActor func localEmbeddingSettingsRejectRemoteEndpointBeforePreparation() async {
        let service = SemanticKnowledgeSearch(), search = KnowledgeSearchCoordinator(knowledge: LocalKnowledge(persistenceURL: nil), service: service)
        search.provider = .localServer
        search.embeddingEndpoint = "https://example.invalid/v1"
        search.embeddingModel = "synthetic-embedding"
        search.prepare()
        await search.waitForPreparation()
        #expect(search.state == .unavailable)
        #expect(await service.preparedModel == nil)
        #expect(search.status.contains("loopback"))
    }

    @Test func clearingUncooperativeInFlightEmbeddingRejectsLateResultAndDoesNotReload() async throws {
        let fixture = Fixture(), backend = try LocalSemanticEmbeddingBackend(selection: selection(), transport: fixture.transport)
        _ = try await backend.prepare(language: "en")
        await fixture.setHeld()
        let request = Task { try await backend.vector(for: "Selected synthetic source") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await fixture.isHolding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(await fixture.isHolding)
        await backend.clear()
        await fixture.release()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(try await backend.vector(for: "Do not reload") == nil)
        #expect(await fixture.requests.count == 2)
        #expect(await fixture.cancelledResponses == 1)
    }

    @Test @MainActor func revokedSourceIsCheckedAtAdmissionAndAfterAnUncooperativeResponse() async throws {
        @MainActor final class Source {
            var current = true
            func validate() throws { guard current else { throw CancellationError() } }
        }
        let source = Source(), fixture = Fixture()
        let backend = try LocalSemanticEmbeddingBackend(selection: selection(), transport: fixture.transport)
        _ = try await backend.prepare(language: "en")
        source.current = false
        await #expect(throws: CancellationError.self) {
            try await backend.vector(for: "Not admitted", sourceAuthorization: { try source.validate() })
        }
        #expect(await fixture.requests.count == 1)
        source.current = true
        await fixture.setHeld()
        let request = Task { try await backend.vector(for: "Admitted synthetic source", sourceAuthorization: { try source.validate() }) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await fixture.isHolding), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(await fixture.isHolding)
        source.current = false
        await fixture.release()
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(await fixture.requests.count == 2)
    }

    @Test func oversizedSourceAndResponseAreRejectedWithoutAcceptingVectors() async throws {
        let fixture = Fixture(), backend = try LocalSemanticEmbeddingBackend(selection: selection(), transport: fixture.transport)
        _ = try await backend.prepare(language: "en")
        await #expect(throws: LocalSemanticEmbeddingBackend.Failure.self) {
            try await backend.vector(for: String(repeating: "x", count: 2_401))
        }
        #expect(await fixture.requests.count == 1)
        await fixture.setReply(String(repeating: "x", count: LocalSemanticEmbeddingBackend.maximumResponseBytes + 1))
        await #expect(throws: LocalSemanticEmbeddingBackend.Failure.self) { try await backend.vector(for: "Small source") }
        #expect(await fixture.requests.count == 2)
    }
}

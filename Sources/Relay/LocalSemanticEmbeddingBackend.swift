import Foundation

/// An explicitly chosen local embedding server. Preparation sends one synthetic
/// passage; subsequent queries send only the coordinator's currently scoped text.
/// A literal loopback endpoint is required, with no credentials, redirects or
/// automatic provider fallback. A local server's own behavior is outside Relay.
actor LocalSemanticEmbeddingBackend: SemanticEmbeddingBackend {
    nonisolated struct Response: Sendable {
        let url: URL
        let status: Int
        let data: Data
    }
    nonisolated struct Transport: Sendable {
        let send: @Sendable (URLRequest) async throws -> Response
    }
    nonisolated enum Failure: Error, LocalizedError {
        case malformedResponse, responseLimit, unavailable
        var errorDescription: String? {
            switch self {
            case .malformedResponse: "The local embedding model returned invalid vectors or a different model identity."
            case .responseLimit: "The local embedding response exceeded its bounded limit."
            case .unavailable: "The local embedding server is unavailable. Start the selected model locally and prepare again."
            }
        }
    }
    static let maximumResponseBytes = 512 * 1_024
    private let selection: LMStudioSelection
    private let transport: Transport
    private var dimension: Int?
    private var probe: [Double]?
    private var generation = 0
    private var requests: [UUID: Task<Response, any Error>] = [:]

    init(selection: LMStudioSelection, transport: Transport = LocalSemanticEmbeddingHTTPTransport.make()) {
        self.selection = selection; self.transport = transport
    }

    func prepare(language: String) async throws -> SemanticEmbeddingDescriptor? {
        generation += 1
        let expected = generation
        dimension = nil; probe = nil
        let vector = try await request(SemanticKnowledgeSearch.preparationProbe)
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
        dimension = vector.count; probe = vector
        return .init(language: language, revision: 0, dimension: vector.count,
                     identity: "local:\(selection.endpoint.baseURL.absoluteString):\(selection.modelID)",
                     displayName: "Local embedding model \(selection.modelID)")
    }

    func vector(for text: String) async throws -> [Double]? {
        try await vector(for: text, sourceAuthorization: nil)
    }

    func vector(for text: String, sourceAuthorization: (@MainActor @Sendable () throws -> Void)?) async throws -> [Double]? {
        guard let dimension else { return nil }
        if text == SemanticKnowledgeSearch.preparationProbe { return probe }
        let expected = generation
        let vector = try await request(text, sourceAuthorization: sourceAuthorization)
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
        guard vector.count == dimension else { throw Failure.malformedResponse }
        return vector
    }

    func clear() {
        generation += 1; dimension = nil; probe = nil
        for request in requests.values { request.cancel() }
    }

    private func request(_ text: String, sourceAuthorization: (@MainActor @Sendable () throws -> Void)? = nil) async throws -> [Double] {
        try Task.checkCancellation()
        guard requests.isEmpty else { throw LMStudioFailure.busy }
        guard !text.isEmpty, text.utf8.count <= SemanticKnowledgeSearch.maximumChunkBytes, !text.contains("\0") else {
            throw Failure.malformedResponse
        }
        let url = selection.endpoint.baseURL.appending(path: "embeddings")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(Payload(model: selection.modelID, input: [text], encoding_format: "float"))
        let expected = generation
        try await sourceAuthorization?()
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
        guard requests.isEmpty else { throw LMStudioFailure.busy }
        let id = UUID(), transport = transport
        let operation = Task { try await transport.send(request) }
        requests[id] = operation
        defer { requests.removeValue(forKey: id) }
        let response = try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: { operation.cancel() }
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
        try await sourceAuthorization?()
        guard generation == expected else { throw CancellationError() }
        guard response.url == url else { throw LMStudioFailure.invalidEndpoint }
        guard (200...299).contains(response.status) else { throw LMStudioFailure.httpStatus(response.status) }
        guard response.data.count <= Self.maximumResponseBytes else { throw Failure.responseLimit }
        guard let payload = try? JSONDecoder().decode(Reply.self, from: response.data),
              payload.model.map({ LMStudioProtocolID.same($0, selection.modelID) }) ?? true,
              payload.data.count == 1, payload.data[0].index == 0 else { throw Failure.malformedResponse }
        let vector = payload.data[0].embedding
        guard (1...SemanticKnowledgeSearch.maximumDimension).contains(vector.count), vector.allSatisfy(\.isFinite) else {
            throw Failure.malformedResponse
        }
        let norm = vector.reduce(0.0) { $0 + $1 * $1 }
        guard norm.isFinite, norm > 1e-24 else { throw Failure.malformedResponse }
        return vector
    }

    nonisolated private struct Payload: Encodable { let model: String; let input: [String]; let encoding_format: String }
    nonisolated private struct Reply: Decodable {
        nonisolated struct Entry: Decodable { let index: Int; let embedding: [Double] }
        let model: String?
        let data: [Entry]
    }
}

nonisolated enum LocalSemanticEmbeddingHTTPTransport {
    private final class Delegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
    static func make() -> LocalSemanticEmbeddingBackend.Transport {
        .init(send: { request in
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let port = parts.port else { throw LMStudioFailure.invalidEndpoint }
            let endpoint = try LMStudioEndpoint(baseURL: "http://\(parts.percentEncodedHost ?? ""):\(port)/v1")
            guard url == endpoint.baseURL.appending(path: "embeddings"), request.httpMethod == "POST",
                  request.httpBody != nil,
                  ["Authorization", "Proxy-Authorization", "X-API-Key", "Cookie"].allSatisfy({ request.value(forHTTPHeaderField: $0) == nil }) else {
                throw LMStudioFailure.invalidEndpoint
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil; configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
            configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 30
            configuration.waitsForConnectivity = false; configuration.allowsCellularAccess = false
            let session = URLSession(configuration: configuration, delegate: Delegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.url == url else { throw LMStudioFailure.invalidEndpoint }
                guard (200...299).contains(http.statusCode) else { throw LMStudioFailure.httpStatus(http.statusCode) }
                guard response.expectedContentLength <= Int64(LocalSemanticEmbeddingBackend.maximumResponseBytes) else {
                    throw LocalSemanticEmbeddingBackend.Failure.responseLimit
                }
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < LocalSemanticEmbeddingBackend.maximumResponseBytes else { throw LocalSemanticEmbeddingBackend.Failure.responseLimit }
                    data.append(byte)
                }
                return .init(url: url, status: http.statusCode, data: data)
            } catch {
                if error is CancellationError { throw CancellationError() }
                if error is LMStudioFailure || error is LocalSemanticEmbeddingBackend.Failure { throw error }
                throw LocalSemanticEmbeddingBackend.Failure.unavailable
            }
        })
    }
}

import Foundation
import Testing
@testable import Relay

/// Run this opt-in test alone, using --filter IndependentModelTimingTests. Other
/// native tests can change the SDK's process-global experimental flags. This
/// diagnostic bypasses the production router's shared lease; it does not enable
/// simultaneous generation in the product or establish GPU kernel concurrency.
@Suite(.serialized)
@MainActor struct IndependentModelTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_DUAL_MODEL_PRIMARY_PATH"] != nil
        && ProcessInfo.processInfo.environment["RELAY_DUAL_MODEL_SECONDARY_PATH"] != nil), .timeLimit(.minutes(15)))
    func twoWarmGPUClientsCompareSequentialAndOverlappingSyntheticProposals() async throws {
        let environment = ProcessInfo.processInfo.environment
        let primaryPath = try #require(environment["RELAY_DUAL_MODEL_PRIMARY_PATH"])
        let secondaryPath = try #require(environment["RELAY_DUAL_MODEL_SECONDARY_PATH"])
        let primaryConfiguration = ModelConfiguration(modelPath: primaryPath, computeBackend: "gpu",
            model: URL(fileURLWithPath: primaryPath).deletingPathExtension().lastPathComponent)
        let secondaryConfiguration = ModelConfiguration(modelPath: secondaryPath, computeBackend: "gpu",
            model: URL(fileURLWithPath: secondaryPath).deletingPathExtension().lastPathComponent)
        let primaryURL = try LocalModelClient.validatedModelURL(primaryConfiguration)
        let secondaryURL = try LocalModelClient.validatedModelURL(secondaryConfiguration)
        try #require(primaryURL != secondaryURL, "Supply two distinct existing local model packages.")

        var loads = 0
        let primary = LocalModelClient(runtimeFactory: { url, backend, cache in
            loads += 1
            return try await NativeLocalModelRuntime.load(url: url, backend: backend, cache: cache)
        })
        let secondary = LocalModelClient(runtimeFactory: { url, backend, cache in
            loads += 1
            return try await NativeLocalModelRuntime.load(url: url, backend: backend, cache: cache)
        })
        defer { primary.unload(); secondary.unload() }

        // Initialization is sequential and uses identical GPU/text flags. Neither
        // completion changes its configuration or loads another engine afterward.
        try await primary.load(configuration: primaryConfiguration)
        try await secondary.load(configuration: secondaryConfiguration)
        let definitions = MacTools.definitions.filter { $0.name == "read_file" }
        try #require(definitions.count == 1)
        let primaryRequest = Self.messages(path: Self.primarySyntheticPath)
        let secondaryRequest = Self.messages(path: Self.secondarySyntheticPath)
        let primaryWarmup = try await primary.complete(messages: primaryRequest, tools: definitions,
            configuration: primaryConfiguration)
        let secondaryWarmup = try await secondary.complete(messages: secondaryRequest, tools: definitions,
            configuration: secondaryConfiguration)
        try #require(Self.valid(primaryWarmup, path: Self.primarySyntheticPath, definitions: definitions),
            "Primary warmup must propose the exact synthetic read; nothing is executed.")
        try #require(Self.valid(secondaryWarmup, path: Self.secondarySyntheticPath, definitions: definitions),
            "Secondary warmup must propose the exact synthetic read; nothing is executed.")
        try #require(primary.isLoaded && secondary.isLoaded && loads == 2)

        var sequential: [Measurement] = []
        var overlapping: [Measurement] = []
        for round in 0..<3 {
            // Alternate the first measured mode to reduce a fixed order bias.
            let modes = round.isMultiple(of: 2) ? [false, true] : [true, false]
            for overlap in modes {
                let measurement = try await Self.measurePair(overlap: overlap,
                    primary: primary, secondary: secondary,
                    primaryConfiguration: primaryConfiguration, secondaryConfiguration: secondaryConfiguration,
                    primaryRequest: primaryRequest, secondaryRequest: secondaryRequest, definitions: definitions)
                if overlap { overlapping.append(measurement) }
                else { sequential.append(measurement) }
                Self.report(mode: overlap ? "overlapping_requested" : "sequential", round: round + 1,
                    measurement: measurement)
            }
        }
        Self.reportSummary(mode: "sequential", measurements: sequential)
        Self.reportSummary(mode: "overlapping_requested", measurements: overlapping)
        #expect(sequential.count == 3 && sequential.reduce(0, { $0 + $1.validated }) == 6)
        #expect(overlapping.count == 3 && overlapping.reduce(0, { $0 + $1.validated }) == 6)
        #expect(loads == 2, "Both measured modes must use the same resident engines.")
        #expect(primary.conversationMetrics.created == 7 && secondary.conversationMetrics.created == 7)
        print("Independent model timing: three warm pairs per mode in alternating order; no actions executed, no KV reuse, no measured GPU kernel overlap, no statistical speedup claim. Request latencies cover each LocalModelClient.complete call. Production routing remains serialized.")
    }

    private static let primarySyntheticPath = "/SYNTHETIC/relay-independent-primary.txt"
    private static let secondarySyntheticPath = "/SYNTHETIC/relay-independent-secondary.txt"

    private static func messages(path: String) -> [ModelMessage] {
        [
            .init(role: "system", content: "This is a synthetic proposal-only timing test. Return exactly one read_file call with exactly the requested path. Do not summarize, inspect other sources, or claim that a read was executed. Relay will validate the proposal without executing it."),
            .init(role: "user", content: "Propose reading this exact fictional file: \(path)")
        ]
    }

    private static func valid(_ reply: ModelReply, path: String, definitions: [ToolDefinition]) -> Bool {
        guard reply.toolCalls.count == 1, let call = reply.toolCalls.first,
              call.name == "read_file", call.arguments == ["path": .string(path)] else { return false }
        do { try ToolPolicy.validate(call, against: definitions); return true }
        catch { return false }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let value = duration.components
        return Double(value.seconds) + Double(value.attoseconds) / 1_000_000_000_000_000_000
    }

    private struct TimedReply: Sendable {
        let reply: ModelReply
        let seconds: Double
    }

    private struct Measurement {
        let wallSeconds: Double
        let validated: Int
        let primaryRequestSeconds: Double
        let secondaryRequestSeconds: Double
    }

    private static func timedProposal(client: LocalModelClient, configuration: ModelConfiguration,
                                      messages: [ModelMessage], definitions: [ToolDefinition]) async throws -> TimedReply {
        let start = ContinuousClock.now
        let reply = try await client.complete(messages: messages, tools: definitions, configuration: configuration)
        return TimedReply(reply: reply, seconds: seconds(start.duration(to: ContinuousClock.now)))
    }

    private static func measurePair(overlap: Bool, primary: LocalModelClient, secondary: LocalModelClient,
                                    primaryConfiguration: ModelConfiguration, secondaryConfiguration: ModelConfiguration,
                                    primaryRequest: [ModelMessage], secondaryRequest: [ModelMessage],
                                    definitions: [ToolDefinition]) async throws -> Measurement {
        let start = ContinuousClock.now
        let pair: (TimedReply, TimedReply)
        if overlap {
            async let first = timedProposal(client: primary, configuration: primaryConfiguration,
                messages: primaryRequest, definitions: definitions)
            async let second = timedProposal(client: secondary, configuration: secondaryConfiguration,
                messages: secondaryRequest, definitions: definitions)
            // Structured children settle before their clients can be unloaded,
            // including on error. Each client has only one outstanding request.
            pair = try await (first, second)
        } else {
            let first = try await timedProposal(client: primary, configuration: primaryConfiguration,
                messages: primaryRequest, definitions: definitions)
            let second = try await timedProposal(client: secondary, configuration: secondaryConfiguration,
                messages: secondaryRequest, definitions: definitions)
            pair = (first, second)
        }
        let wallSeconds = seconds(start.duration(to: ContinuousClock.now))
        let validated = [valid(pair.0.reply, path: primarySyntheticPath, definitions: definitions),
                         valid(pair.1.reply, path: secondarySyntheticPath, definitions: definitions)].filter { $0 }.count
        return Measurement(wallSeconds: wallSeconds, validated: validated,
            primaryRequestSeconds: pair.0.seconds, secondaryRequestSeconds: pair.1.seconds)
    }

    private static func report(mode: String, round: Int, measurement: Measurement) {
        print("Independent model timing: mode=\(mode), round=\(round), backend=gpu, pairWallSeconds=\(measurement.wallSeconds), validated=\(measurement.validated)/2, primaryRequestSeconds=\(measurement.primaryRequestSeconds), secondaryRequestSeconds=\(measurement.secondaryRequestSeconds), toolsExecuted=0")
    }

    private static func reportSummary(mode: String, measurements: [Measurement]) {
        let wall = measurements.map(\.wallSeconds).sorted()
        let primary = measurements.map(\.primaryRequestSeconds).sorted()
        let secondary = measurements.map(\.secondaryRequestSeconds).sorted()
        // Exactly three samples are collected by the fixed loop above.
        guard wall.count == 3, primary.count == 3, secondary.count == 3 else { return }
        let validated = measurements.reduce(0) { $0 + $1.validated }
        print("Independent model timing summary: mode=\(mode), pairs=3, medianPairWallSeconds=\(wall[1]), validated=\(validated)/6, primaryRequestMedianSeconds=\(primary[1]), primaryRequestRangeSeconds=\(primary[0])...\(primary[2]), secondaryRequestMedianSeconds=\(secondary[1]), secondaryRequestRangeSeconds=\(secondary[0])...\(secondary[2]), toolsExecuted=0")
    }
}

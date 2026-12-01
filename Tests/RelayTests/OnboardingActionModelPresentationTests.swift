import AppKit
import SwiftUI
import Testing
@testable import Relay

/// Actual optional setup component with an inert checker and one-byte synthetic
/// package. These renders do not download weights, load a model or run actions.
@MainActor struct OnboardingActionModelPresentationTests {
    @Test func collapsedSummaryFollowsTheCheckedRoleWhileAnotherCandidateIsStaged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-action-summary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("First synthetic model.litertlm")
        let second = root.appendingPathComponent("Second synthetic model.litertlm")
        try Data([1]).write(to: first); try Data([2]).write(to: second)
        let primary = ModelConfiguration(modelPath: "/synthetic/main.litertlm", model: "Synthetic main")
        let preferences = ActionModelPreferences()
        let hardware = MacReadiness.evaluate(architecture: "arm64", osMajor: 15,
            memoryBytes: 16 * 1_073_741_824, freeBytes: 40_000_000_000)
        let setup = OnboardingActionModelSetup(preferences: preferences, downloads: [], primary: { primary }, check: {
            do {
                let (id, selected) = try preferences.beginCheck()
                preferences.finishCheck(id, model: selected, error: nil)
            } catch { Issue.record("Synthetic check could not begin: \(error)") }
        }, hardware: hardware)
        let card = OnboardingActionModelCard(setup: setup, primary: primary, primaryTitle: "Synthetic main",
            hardware: hardware, externallyBusy: false)
        #expect(card.summaryText == "Main model only")
        setup.importPackage(first)
        #expect(card.summaryText.contains("needs a check"))
        await setup.checkSelected()
        #expect(card.summaryText.contains("Enabled") && card.summaryText.contains("First synthetic model"))
        setup.importPackage(second)
        #expect(setup.phase == .prepared && setup.canCheckSelected)
        #expect(card.summaryText.contains("First synthetic model") && !card.summaryText.contains("Second synthetic model"))
        preferences.setEnabled(false)
        #expect(setup.checkedActionModel == nil && card.summaryText.contains("Main model only"))
        setup.skip()
        #expect(card.summaryText == "Main model only")
    }

    @Test func failedCheckExposesRecoveryAndGuidanceMatchesPrimaryRouting() async throws {
        let primary = try ActionModelLocalServerSelection.configuration(port: "1234", modelID: "Synthetic main")
        let preferences = ActionModelPreferences()
        let hardware = MacReadiness.evaluate(architecture: "arm64", osMajor: 15,
            memoryBytes: 16 * 1_073_741_824, freeBytes: 40_000_000_000)
        let setup = OnboardingActionModelSetup(preferences: preferences, downloads: [], primary: { primary }, check: {
            do {
                let (id, selected) = try preferences.beginCheck()
                preferences.finishCheck(id, model: selected, error: RelayError.message("Synthetic failed check"))
            } catch { Issue.record("Synthetic check could not begin: \(error)") }
        }, hardware: hardware)
        setup.selectLocalServer(port: "9317", modelID: "Synthetic action model")
        await setup.checkSelected()
        let card = OnboardingActionModelCard(setup: setup, primary: primary, primaryTitle: "Synthetic main",
            hardware: hardware, externallyBusy: false)
        #expect(card.summaryText.contains("needs attention") && card.summaryText.contains("main model only"))
        #expect(setup.canCheckSelected && card.capabilityDescription.contains("at once"))
        for backend in [LocalBackend.codexCLI, .claudeCLI] {
            let cli = OnboardingActionModelCard(setup: setup, primary: .init(backend: backend), primaryTitle: "Synthetic CLI",
                hardware: hardware, externallyBusy: false)
            #expect(cli.capabilityDescription.contains("in sequence") && !cli.capabilityDescription.contains("at once"))
        }
        let unconfigured = OnboardingActionModelCard(setup: setup, primary: ModelConfiguration(), primaryTitle: "Choose a model",
            hardware: hardware, externallyBusy: false)
        #expect(unconfigured.capabilityDescription.contains("main model first"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_MODEL_FEATURE_RENDER_DIR"] != nil))
    func renderOptionalActionModelStatesAtConstrainedAndNormalWidths() async throws {
        let destination = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RELAY_MODEL_FEATURE_RENDER_DIR"]))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relay-onboarding-action-render-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Synthetic action model.litertlm")
        try Data([1]).write(to: file)
        let hardware = MacReadiness.evaluate(architecture: "arm64", osMajor: 15,
            memoryBytes: 16 * 1_073_741_824, freeBytes: 40_000_000_000)
        let primary = ModelConfiguration(backend: .lmStudio,
            lmStudio: try LMStudioConfiguration(endpoint: LMStudioEndpoint(host: .ipv4, port: 1234), modelID: "Synthetic main planner"))
        let originalAppearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = originalAppearance }
        for state in ["initial", "advanced", "prepared", "ready", "failed", "skipped", "checking", "server-prepared", "server-ready", "server-failed", "server-checking", "server-busy", "server-limited-memory"] {
            let stateHardware = state == "server-limited-memory"
                ? MacReadiness.evaluate(architecture: "arm64", osMajor: 15, memoryBytes: 4 * 1_073_741_824, freeBytes: 40_000_000_000)
                : hardware
            let preferences = ActionModelPreferences()
            let held = HeldPresentationCheck()
            let setup = OnboardingActionModelSetup(preferences: preferences,
                downloads: [ModelDownload(directory: root), ModelDownload(manifest: .gemma4E4B, directory: root)],
                primary: { primary }, check: {
                    do {
                        let (id, selected) = try preferences.beginCheck()
                        if state.hasSuffix("checking") { await held.wait() }
                        guard !Task.isCancelled else { return }
                        preferences.finishCheck(id, model: selected,
                            error: state.hasSuffix("failed") ? RelayError.message("Synthetic check failure. Retry or use the main model.") : nil)
                    } catch { Issue.record("Synthetic checker did not receive a staged package: \(error)") }
                }, hardware: stateHardware)
            if state.hasPrefix("server-") {
                setup.selectLocalServer(port: "9317", modelID: "synthetic-local-tool-model")
            } else if state != "initial" && state != "advanced" && state != "skipped" { setup.importPackage(file) }
            if state.hasSuffix("ready") || state.hasSuffix("failed") { await setup.checkSelected() }
            var checkTask: Task<Void, Never>?
            if state.hasSuffix("checking") {
                checkTask = Task { await setup.checkSelected() }
                for _ in 0..<1_000 {
                    if held.entered { break }
                    await Task.yield()
                }
                #expect(held.entered && setup.phase == .checking)
            }
            defer { checkTask?.cancel(); setup.leave(); held.resume() }
            if state == "skipped" { setup.skip() }
            switch state {
            case "initial", "advanced": #expect(!setup.canCheckSelected && preferences.model == nil)
            case "prepared", "server-prepared", "server-busy", "server-limited-memory": #expect(setup.phase == .prepared && setup.canCheckSelected)
            case "ready", "server-ready": #expect(setup.phase == .ready && preferences.readyModel != nil)
            case "failed", "server-failed": #expect(setup.phase == .failed && setup.canCheckSelected && preferences.readyModel == nil)
            case "checking", "server-checking": #expect(setup.isChecking)
            default: #expect(setup.phase == .skipped && !preferences.enabled)
            }
            for dark in [false, true] {
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for width in [420, 720] {
                    let content = OnboardingActionModelCard(setup: setup, primary: primary,
                        primaryTitle: "Synthetic main planner", hardware: stateHardware, externallyBusy: state == "server-busy",
                        initiallyExpanded: true, initiallyAdvancedExpanded: state == "advanced")
                        .padding(20).frame(width: CGFloat(width))
                        .background(dark ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let bitmap = try captureNativeForm(content, width: width, dark: dark)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: destination.appendingPathComponent("onboarding-action-\(dark ? "dark" : "light")-\(width)-\(state).png"))
                    #expect(bitmap.pixelsWide == width)
                    #expect(bitmap.pixelsHigh > 240)
                    if ["initial", "ready", "failed", "skipped", "checking", "server-checking"].contains(state) {
                        let collapsed = OnboardingActionModelCard(setup: setup, primary: primary, primaryTitle: "Synthetic main planner",
                            hardware: stateHardware, externallyBusy: false)
                            .padding(20).frame(width: CGFloat(width))
                            .background(dark ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white)
                            .environment(\.colorScheme, dark ? .dark : .light)
                        let compact = try captureNativeForm(collapsed, width: width, dark: dark, minimumHeight: 80)
                        let png = try #require(compact.representation(using: .png, properties: [:]))
                        try png.write(to: destination.appendingPathComponent("onboarding-action-collapsed-\(dark ? "dark" : "light")-\(width)-\(state).png"))
                        #expect(compact.pixelsHigh < bitmap.pixelsHigh)
                    }
                }
            }
            checkTask?.cancel()
            setup.leave()
            held.resume()
            await checkTask?.value
        }
    }

    /// ImageRenderer substitutes warning bars for AppKit-backed text fields.
    /// An attached, never-presented window lets the real control hierarchy draw
    /// into a one-pixel-per-point bitmap without taking focus from the user.
    private func captureNativeForm<Content: View>(_ content: Content, width: Int, dark: Bool, minimumHeight: CGFloat = 240) throws -> NSBitmapImageRep {
        let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
        // SwiftUI resolves Relay's adaptive colors while laying out native
        // layers, before cacheDisplay. Keep every synchronous phase under the
        // same isolated override; no saved appearance preference is changed.
        return try RelayColors.withDrawingAppearance(dark ? .dark : .light) {
            var captured: Result<NSBitmapImageRep, any Error>?
            appearance.performAsCurrentDrawingAppearance {
                captured = Result { try drawNativeForm(content, width: width, appearance: appearance, minimumHeight: minimumHeight) }
            }
            let result = try #require(captured)
            return try result.get()
        }
    }

    private func drawNativeForm<Content: View>(_ content: Content, width: Int, appearance: NSAppearance, minimumHeight: CGFloat) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: content.fixedSize(horizontal: false, vertical: true))
        let initialHeight = max(1, ceil(host.fittingSize.height))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: initialHeight),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        host.appearance = appearance
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        host.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: initialHeight)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let height = ceil(host.fittingSize.height)
        try #require(height.isFinite && height > minimumHeight && height < 2_000)
        let size = NSSize(width: CGFloat(width), height: height)
        window.setContentSize(size)
        host.setFrameSize(size)
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: width, pixelsHigh: Int(height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    @MainActor private final class HeldPresentationCheck {
        private(set) var entered = false
        private var resumed = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            entered = true
            guard !resumed else { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func resume() { resumed = true; continuation?.resume(); continuation = nil }
    }
}

import AppKit
import SwiftUI
import Testing
@testable import Relay

/// Offscreen rendering of the actual settings components with synthetic model
/// identifiers and bundled workflow text. Never connects a provider or Store.
@MainActor struct ModelFeaturesPresentationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RELAY_MODEL_FEATURE_RENDER_DIR"] != nil))
    func renderExpandedSettingsAtConstrainedAndNormalWidths() throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RELAY_MODEL_FEATURE_RENDER_DIR"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = original }
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for width in [420, 720] {
                for state in ["off", "checking", "ready", "unavailable"] {
                    let preferences = ActionModelPreferences()
                    if state != "off" {
                        preferences.select(ModelConfiguration(backend: .lmStudio,
                            lmStudio: try LMStudioConfiguration(endpoint: LMStudioEndpoint(host: .ipv4, port: 1234), modelID: "sample-action-model")))
                        let (id, model) = try preferences.beginCheck()
                        if state != "checking" {
                            preferences.finishCheck(id, model: model,
                                error: state == "ready" ? nil : RelayError.message("Synthetic unavailable-model example."))
                        }
                    }
                    let content = VStack(alignment: .leading, spacing: 24) {
                        Text("Models and workflow skills").font(RelayPageStyle.sectionTitle)
                        ActionModelSettingsView(preferences: preferences, busy: false,
                            check: {}, initiallyExpanded: true)
                        Divider()
                        RelaySkillsSettingsView(busy: false, initiallyExpanded: true, includeLocalSkills: false)
                    }
                    .padding(24).frame(width: CGFloat(width))
                    .background(dark ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    let renderer = ImageRenderer(content: content)
                    renderer.scale = 1
                    let image = try RelayColors.withDrawingAppearance(dark ? .dark : .light) {
                        try #require(renderer.cgImage)
                    }
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appendingPathComponent("models-\(dark ? "dark" : "light")-\(width)-\(state).png"))
                    #expect(image.width == width)
                    #expect(image.height > 300)
                }
            }
        }
    }
}

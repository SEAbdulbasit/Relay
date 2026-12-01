import SwiftUI
import UniformTypeIdentifiers

struct ActionModelSettingsView: View {
    let preferences: ActionModelPreferences
    let busy: Bool
    let check: () async -> Void
    let cancel: () -> Void
    let canChange: () -> Bool
    @State private var choosing = false
    @State private var expanded: Bool
    @State private var serverPort = "1234"
    @State private var serverModel = ""
    @State private var configurationError: String?

    init(preferences: ActionModelPreferences, busy: Bool,
         check: @escaping () async -> Void, cancel: @escaping () -> Void = {},
         canChange: @escaping () -> Bool = { true }, initiallyExpanded: Bool = false) {
        self.preferences = preferences; self.busy = busy; self.check = check
        self.cancel = cancel
        self.canChange = canChange
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        DisclosureGroup("Separate model for simple actions", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("A local model can propose simple tool calls. With two independent calculations or file reads, both models can work at once. The workspace model handles any follow-up that uses the results.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                Toggle("Use local action model", isOn: Binding(get: { preferences.enabled }, set: { if canChange() { preferences.setEnabled($0) } }))
                    .disabled(busy || preferences.checking || preferences.model == nil)
                if let model = preferences.model {
                    Text(model.localModelDisplayName).font(RelayPageStyle.body)
                    if model.backend == .liteRTLM {
                        Picker("Compute", selection: Binding(get: { model.computeBackend }, set: { if canChange() { preferences.setComputeBackend($0) } })) {
                            Text("CPU").tag("cpu")
                            Text("GPU").tag("gpu")
                        }.pickerStyle(.segmented)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { controls }
                    VStack(alignment: .leading, spacing: 8) { controls }
                }
                DisclosureGroup("Choose an independent local server model") {
                    ActionModelLocalServerPicker(port: $serverPort, modelID: $serverModel,
                        disabled: busy || preferences.checking, accessibilityPrefix: "settings.actionModel.server") { port, modelID in
                            do {
                                guard canChange(), !preferences.checking else { throw RelayError.message("Stop the current task or model check before changing the action model.") }
                                preferences.select(try ActionModelLocalServerSelection.configuration(port: port, modelID: modelID))
                                configurationError = nil
                            } catch { configurationError = error.localizedDescription }
                        }
                        .padding(.top, 8)
                }
                Text(preferences.status).font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                    .accessibilityIdentifier("settings.actionModel.status")
                if let configurationError {
                    Text(configurationError).font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                }
                Text("For FunctionGemma, use a package tuned for these tools. More than one loaded model uses additional memory. The check does not execute any actions.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                Text("This Mac has \(ProcessInfo.processInfo.physicalMemory / (1_024 * 1_024 * 1_024)) GB of unified memory. Start with a small action model and compare its measured task time with your workspace model.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
            }.padding(.top, 12)
                .disabled(busy || preferences.checking)
            if preferences.checking {
                Button("Stop check", action: cancel).padding(.top, 8)
            }
        }
        .accessibilityIdentifier("settings.actionModel")
        .onAppear {
            if let server = preferences.model?.lmStudio {
                serverPort = String(server.endpoint.port); serverModel = server.modelID
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType(filenameExtension: "litertlm") ?? .data]) { result in
            guard canChange(), !preferences.checking else {
                configurationError = "Stop the current task or model check before changing the action model."
                return
            }
            if case .success(let url) = result { preferences.select(url: url) }
        }
    }

    @ViewBuilder private var controls: some View {
        Button("Choose local package…") { choosing = true }
        Button(preferences.checking ? "Checking…" : "Check model") {
            guard canChange(), !preferences.checking else { return }
            Task { await check() }
        }
            .disabled(preferences.model == nil || !preferences.enabled)
    }
}

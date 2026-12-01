import SwiftUI
import UniformTypeIdentifiers

/// Optional setup uses the existing model downloads and the separate action-model
/// preferences. Opening this section never downloads, loads or selects a model.
struct OnboardingActionModelCard: View {
    @Bindable var setup: OnboardingActionModelSetup
    let primary: ModelConfiguration
    let primaryTitle: String
    let hardware: MacReadiness
    let externallyBusy: Bool
    @State private var expanded: Bool
    @State private var importing = false
    @State private var importError: String?
    @State private var advancedExpanded: Bool
    @State private var serverExpanded: Bool
    @State private var serverPort: String
    @State private var serverModel: String

    init(setup: OnboardingActionModelSetup, primary: ModelConfiguration, primaryTitle: String,
         hardware: MacReadiness, externallyBusy: Bool, initiallyExpanded: Bool = false,
         initiallyAdvancedExpanded: Bool = false) {
        self.setup = setup; self.primary = primary; self.primaryTitle = primaryTitle
        self.hardware = hardware; self.externallyBusy = externallyBusy
        _expanded = State(initialValue: initiallyExpanded)
        _advancedExpanded = State(initialValue: initiallyAdvancedExpanded || setup.isServerSelection)
        _serverExpanded = State(initialValue: setup.isServerSelection)
        _serverPort = State(initialValue: String(setup.localServerSelection?.endpoint.port ?? 1234))
        _serverModel = State(initialValue: setup.localServerSelection?.modelID ?? "")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text(capabilityDescription)
                    .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Main model: \(primaryTitle)")
                    .font(.relayCaptionStrong).foregroundStyle(RelayColors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if setup.selectedManifest != nil || setup.selectedPackageName == nil {
                    catalogPicker
                } else if let package = setup.selectedPackageName {
                    Text("Selected action model: \(package)").font(.relayCaptionStrong)
                        .foregroundStyle(RelayColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if setup.isServerSelection {
                    Text("The local server manages its model. Memory use depends on the model and server configuration.")
                        .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !hardware.supported {
                    Text(hardware.summary).font(.relayCaption).foregroundStyle(RelayColors.accentAmber)
                } else {
                    Text("Loaded on-device models share this Mac’s \(hardware.memoryGB) GB of memory.")
                        .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let download = setup.download, download.isBusy || setup.phase == .downloading || setup.phase == .verifying {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: download.progress)
                            .accessibilityLabel("Action model package progress")
                        Text("\(Self.size(download.receivedBytes)) / \(Self.size(download.totalBytes)) · \(download.status)")
                            .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { preparationControls }
                    VStack(alignment: .leading, spacing: 8) { preparationControls }
                }

                if let displayStatus {
                    Text(displayStatus)
                        .font(.relayCaption).foregroundStyle(setup.errorMessage == nil ? RelayColors.textSecondary : RelayColors.accentAmber)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .accessibilityIdentifier("onboarding.actionModel.status")
                }
                if let importError {
                    Text(importError).font(.relayCaption).foregroundStyle(RelayColors.accentAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DisclosureGroup("Other model options", isExpanded: $advancedExpanded) {
                    advancedControls.padding(.top, 8)
                }
                .font(.relayCallout)
                .accessibilityIdentifier("onboarding.actionModel.advanced")

                alternativeControls
                Text("You can change this later in Settings → AI Models.")
                    .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 12)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Separate action model").font(.relayCallout.weight(.medium))
                    Text("Optional").font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                }
                Text(summaryText).font(.relayCaption)
                    .foregroundStyle(importError != nil || setup.phase == .failed ? RelayColors.accentAmber : RelayColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding.actionModel.summary")
            }
        }
        .padding(16)
        .relayFormSection()
        .accessibilityIdentifier("onboarding.actionModel")
        .onChange(of: setup.localServerSelection) { _, selected in
            if let selected {
                serverPort = String(selected.endpoint.port); serverModel = selected.modelID
                advancedExpanded = true; serverExpanded = true
            } else { serverExpanded = false }
            importError = nil
        }
        .onChange(of: setup.selectedPackageName) { _, _ in importError = nil }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "litertlm") ?? .data]) { result in
            guard !externallyBusy, !setup.isBusy else {
                importError = "Wait for the current model operation to finish, then import the package again."
                return
            }
            switch result {
            case .success(let url): importError = nil; setup.importPackage(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { importError = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var preparationControls: some View {
        if setup.isBusy {
            Button(setup.isChecking ? "Cancel check" : "Pause setup") { setup.leave() }
                .buttonStyle(RelaySecondaryButtonStyle())
                .accessibilityIdentifier("onboarding.actionModel.cancel")
        } else {
            if setup.phase == .ready, setup.checkedActionModel != nil {
                Button("Recheck selected model") {
                    importError = nil
                    Task { await setup.checkSelected() }
                }
                .buttonStyle(RelaySecondaryButtonStyle())
                .disabled(externallyBusy || !setup.canCheckSelected)
                .accessibilityIdentifier("onboarding.actionModel.check")
            } else if setup.candidateAvailable {
                Button(setup.phase == .failed ? "Retry check & use" : "Check & use") {
                    importError = nil
                    Task { await setup.checkSelected() }
                }
                .buttonStyle(RelayPrimaryButtonStyle())
                .disabled(externallyBusy || !setup.canCheckSelected)
                .accessibilityIdentifier("onboarding.actionModel.check")
            } else if let download = setup.download {
                Button(download.phase == .cancelled || download.phase == .failed ? "Retry download" : "Download model") {
                    importError = nil; setup.startDownload()
                }
                .buttonStyle(RelayPrimaryButtonStyle())
                .disabled(externallyBusy || !hardware.supported || setup.selectedManifest == nil || isPrimary(download.manifest))
                .accessibilityIdentifier("onboarding.actionModel.download")
            } else {
                Text("Choose a catalog model, or use Other model options below.")
                    .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
            }
        }
    }

    @ViewBuilder private var alternativeControls: some View {
        Button("Use main model only") { importError = nil; setup.skip() }
            .buttonStyle(RelayGhostButtonStyle())
            .disabled(externallyBusy)
            .accessibilityIdentifier("onboarding.actionModel.skip")
    }

    private var catalogPicker: some View {
        Picker("Action model", selection: Binding(
            get: { setup.selectedManifest?.filename ?? "" },
            set: { filename in
                guard let manifest = setup.manifests.first(where: { $0.filename == filename }) else { return }
                importError = nil; setup.select(manifest: manifest)
            })) {
            Text("Choose a catalog model").tag("")
            ForEach(setup.manifests, id: \.filename) { manifest in
                Text("\(manifest.displayName) · \(Self.size(manifest.size))\(isPrimary(manifest) ? " · main model" : "")")
                    .tag(manifest.filename).disabled(isPrimary(manifest))
            }
        }
        .font(.relayCallout)
        .disabled(externallyBusy || setup.isBusy || !hardware.supported)
        .accessibilityIdentifier("onboarding.actionModel.catalog")
    }

    private var advancedControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if setup.selectedManifest == nil { catalogPicker }
            Button("Import .litertlm package…") { importError = nil; importing = true }
                .buttonStyle(RelaySecondaryButtonStyle())
                .disabled(externallyBusy || setup.isBusy || !hardware.supported)
                .accessibilityIdentifier("onboarding.actionModel.import")
            if !setup.isServerSelection {
                Picker("Package compute", selection: Binding(get: { setup.computeBackend }, set: { importError = nil; setup.setComputeBackend($0) })) {
                    Text("CPU").tag("cpu")
                    Text("GPU").tag("gpu")
                }
                .pickerStyle(.menu)
                .disabled(externallyBusy || setup.isBusy || !hardware.supported)
                .accessibilityIdentifier("onboarding.actionModel.compute")
            }
            DisclosureGroup("Use a running local server", isExpanded: $serverExpanded) {
                ActionModelLocalServerPicker(port: $serverPort, modelID: $serverModel,
                    disabled: externallyBusy || setup.isBusy,
                    accessibilityPrefix: "onboarding.actionModel.server") { port, modelID in
                        guard !externallyBusy, !setup.isBusy else { return }
                        importError = nil; setup.selectLocalServer(port: port, modelID: modelID)
                    }
                    .padding(.top, 8)
            }
            .accessibilityIdentifier("onboarding.actionModel.server")
        }
    }

    var summaryText: String {
        let selected = setup.selectedPackageName ?? "action model"
        let checked = setup.checkedActionModel?.localModelDisplayName
        if importError != nil || setup.phase == .failed {
            return "Setup needs attention · " + (checked.map { "\($0) remains enabled" } ?? "main model only")
        }
        switch setup.phase {
        case .downloading: return "Installing \(selected)…"
        case .verifying: return "Verifying \(selected)…"
        case .checking: return "Checking \(selected)…"
        default:
            if let checked { return "Enabled · \(checked)" }
            if setup.phase == .skipped { return "Main model only" }
            if setup.phase == .cancelled { return "Main model only · optional setup paused" }
            if setup.phase == .ready { return "Main model only · check the model again" }
            if setup.candidateAvailable { return "Main model only · selected model needs a check" }
            return "Main model only"
        }
    }

    var capabilityDescription: String {
        switch primary.backend {
        case .claudeCLI, .codexCLI:
            return "A separate local model can propose simple tool calls. With \(primary.localProviderName), requests run in sequence; the main model handles planning and follow-up."
        case .liteRTLM, .lmStudio, .openRouter, .customResponses:
            guard primary.inferenceIdentity != nil else { return "Choose and check a main model first. You can also add a separate local model for simple tool calls." }
            return "A separate local model can propose simple tool calls. For independent calculations or file reads, Relay can ask both models at once; the main model handles follow-up."
        }
    }

    private var displayStatus: String? {
        if externallyBusy && !setup.isBusy { return "Wait for the current task or model operation to finish before changing this model." }
        if setup.phase == .skipped || (setup.phase == .idle && !setup.candidateAvailable) { return nil }
        if setup.phase == .ready {
            if setup.checkedActionModel != nil { return nil }
            return "The action model is off or needs a new session check. Check the selected model, or use the main model only."
        }
        return setup.status
    }

    private func isPrimary(_ manifest: ModelManifest) -> Bool {
        primary.backend == .liteRTLM && setup.isPrimaryModel(manifest)
    }
    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

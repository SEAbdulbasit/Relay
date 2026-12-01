import SwiftUI

/// Both entry points use the same literal-loopback configuration. Selecting a
/// candidate does not connect or mark it checked for the current session.
nonisolated enum ActionModelLocalServerSelection {
    static func configuration(port: String, modelID: String) throws -> ModelConfiguration {
        guard let value = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw LMStudioFailure.invalidEndpoint
        }
        let endpoint = try LMStudioEndpoint(host: .ipv4, port: value)
        let server = try LMStudioConfiguration(endpoint: endpoint, modelID: modelID)
        return ModelConfiguration(backend: .lmStudio, lmStudio: server)
    }
}

struct ActionModelLocalServerPicker: View {
    @Binding var port: String
    @Binding var modelID: String
    let disabled: Bool
    let accessibilityPrefix: String
    let select: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Use a model already running in LM Studio or another local server.")
                .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Port on 127.0.0.1", text: $port)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Action model local server port")
                .accessibilityIdentifier(accessibilityPrefix + ".port")
            TextField("Model identifier", text: $modelID)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Action model local server identifier")
                .accessibilityIdentifier(accessibilityPrefix + ".model")
            Button("Select server model") { select(port, modelID) }
                .disabled(port.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier(accessibilityPrefix + ".select")
            Text("Connects to 127.0.0.1. Select the model, then check it to enable it for this session.")
                .font(.relayCaption).foregroundStyle(RelayColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(disabled)
    }
}

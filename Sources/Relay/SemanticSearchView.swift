import SwiftUI

struct SemanticSearchView: View {
    @Bindable var search: KnowledgeSearchCoordinator
    var taskBusy: Bool
    var body: some View {
        DisclosureGroup("Search by meaning · optional") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Find related passages even when the wording differs. Choose Apple language support or an embedding model running on this Mac. Preparation checks synthetic text only.")
                    .font(.relayCaption).lineSpacing(4)
                Picker("Search model", selection: $search.provider) {
                    Text("Apple language support").tag(KnowledgeSearchCoordinator.Provider.apple)
                    Text("Local embedding server").tag(KnowledgeSearchCoordinator.Provider.localServer)
                }.font(.relayCallout).disabled(search.state == .preparing || search.state == .ready)
                if search.provider == .localServer {
                    TextField("Local server address", text: $search.embeddingEndpoint)
                        .textFieldStyle(.roundedBorder)
                        .disabled(search.state == .preparing || search.state == .ready)
                    TextField("Embedding model identifier", text: $search.embeddingModel)
                        .textFieldStyle(.roundedBorder)
                        .disabled(search.state == .preparing || search.state == .ready)
                    Text("Start an embedding model in LM Studio or a compatible local server. Relay accepts only a literal 127.0.0.1 or [::1] HTTP address with /v1. Current selected passages are sent to that local server during searches. Check that your server runs the model locally.")
                        .font(.relayCaption).lineSpacing(4)
                } else {
                    Text("macOS manages its language assets and may need internet during preparation. No source text is supplied in that step.")
                        .font(.relayCaption).lineSpacing(4)
                }
                Picker("Language to check", selection: $search.language) {
                    Text("English").tag("en")
                    Text("Arabic").tag("ar")
                    Text("French").tag("fr")
                    Text("German").tag("de")
                    Text("Spanish").tag("es")
                    Text("Italian").tag("it")
                    Text("Portuguese").tag("pt")
                    Text("Chinese (Simplified)").tag("zh-Hans")
                }.font(.relayCallout).disabled(search.state == .preparing || search.state == .ready)
                HStack {
                    if search.state == .preparing {
                        ProgressView().controlSize(.small)
                        Button("Stop preparing") { search.turnOff() }
                    } else {
                        Button("Prepare local search") { search.prepare() }.disabled(taskBusy || search.state == .ready)
                    }
                    Button("Use keyword search only") { search.turnOff() }.disabled(search.state == .off)
                }.buttonStyle(RelaySecondaryButtonStyle())
                Text(search.status).font(.relayCaption).textSelection(.enabled)
                Text("Searches use the prepared model and current selected sources, with keyword matches retained. Up to four passages per source are selected across the text, including later query matches. Passage limits apply. Results are candidates to review, not proof of a fact. This option starts off after relaunch.")
                    .font(.relayCaption).lineSpacing(4)
            }.padding(.top, 12)
        }
        .font(.relayCallout.weight(.medium))
        .foregroundStyle(RelayColors.textPrimary)
        .disclosureGroupStyle(RelayDisclosureGroupStyle(accent: RelayColors.accentGold))
    }
}

import SwiftUI
import UniformTypeIdentifiers

struct RelaySkillsSettingsView: View {
    let busy: Bool
    let canChange: () -> Bool
    private let includeLocalSkills: Bool
    @State private var catalog = RelaySkillCatalog(skills: [])
    @State private var importing = false
    @State private var status: String?
    @State private var expanded: Bool

    init(busy: Bool, initiallyExpanded: Bool = false, includeLocalSkills: Bool = true, canChange: @escaping () -> Bool = { true }) {
        self.busy = busy; self.includeLocalSkills = includeLocalSkills
        self.canChange = canChange
        _expanded = State(initialValue: initiallyExpanded)
        _catalog = State(initialValue: RelaySkillCatalog.loadDefault(includeLocalSkills: includeLocalSkills))
    }

    var body: some View {
        DisclosureGroup("Workflow skills", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Skills give Relay reusable instructions for a task. Relay discovers the required tools as it works; file access and action reviews still apply.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                ForEach(catalog.skills, id: \.id) { skill in
                    DisclosureGroup(skill.id) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(skill.description).font(RelayPageStyle.body)
                            Text(skill.instructions).font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                                .textSelection(.enabled)
                        }.padding(.top, 8)
                    }
                }
                HStack {
                    Button("Import SKILL.md…") { importing = true }
                    Button("Refresh skills") { refresh() }
                }.disabled(busy)
                if let status {
                    Text(status).font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                        .accessibilityIdentifier("settings.skills.status")
                }
                if catalog.rejectedLocalCount > 0 {
                    Text("\(catalog.rejectedLocalCount) local entries could not be loaded. Use the supported declarative SKILL.md format.")
                        .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                }
                Text("Imported workflows become available to the next task. Gallery skills containing JavaScript or native mobile code need adaptation to Relay’s supported tools.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
                Text("Loaded workflow instructions are included in requests to your selected workspace model.")
                    .font(RelayPageStyle.caption).foregroundStyle(RelayColors.textSecondary)
            }.padding(.top, 12)
        }
        .accessibilityIdentifier("settings.skills")
        .onAppear { refresh() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "md") ?? .plainText]) { result in
            do {
                guard canChange() else { throw RelayError.message("Stop the current task before importing a workflow.") }
                let url = try result.get()
                let skill = try RelaySkillInstaller.install(from: url)
                refresh(); status = "Imported \(skill.id). Its instructions are available to the next task."
            } catch { status = error.localizedDescription }
        }
    }

    private func refresh() {
        catalog = RelaySkillCatalog.loadDefault(includeLocalSkills: includeLocalSkills)
    }
}

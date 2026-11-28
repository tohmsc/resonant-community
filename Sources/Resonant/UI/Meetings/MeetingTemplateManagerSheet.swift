import SwiftUI

/// Modal editor for inspecting built-in Granola note templates and creating/editing custom templates.
struct MeetingTemplateManagerSheet: View {
    let store: MeetingTemplateStore
    @Environment(\.dismiss) private var dismiss

    @State private var nameDraft = ""
    @State private var summaryDraft = ""
    @State private var sections: [MeetingTemplate.SectionSpec] = [
        MeetingTemplate.SectionSpec(title: "Context & Goals", guidance: "What prompted this discussion.", kind: .overview),
        MeetingTemplate.SectionSpec(title: "Key Decisions", guidance: "Choices confirmed and owners.", kind: .decisions),
        MeetingTemplate.SectionSpec(title: "Next Steps", guidance: "Concrete follow-up actions.", kind: .actionItems),
    ]
    @State private var editingTemplateID: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meeting Note Templates")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Choose structured sections tailored to 1:1s, standups, interviews, or custom workflows.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(18)

            Divider()

            HStack(spacing: 0) {
                // Existing templates list
                List {
                    Section("Built-In") {
                        ForEach(MeetingTemplate.builtInTemplates) { template in
                            templateRow(template)
                        }
                    }
                    if !store.customTemplates.isEmpty {
                        Section("Custom") {
                            ForEach(store.customTemplates) { template in
                                templateRow(template)
                                    .contextMenu {
                                        Button("Edit") { loadIntoEditor(template) }
                                        Button("Delete", role: .destructive) {
                                            store.deleteCustomTemplate(id: template.id)
                                            if editingTemplateID == template.id { resetEditor() }
                                        }
                                    }
                            }
                        }
                    }
                }
                .frame(width: 240)

                Divider()

                // Custom template creator / editor
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text(editingTemplateID == nil ? "Create Custom Template" : "Edit Custom Template")
                                .font(.system(size: 14.5, weight: .semibold))
                            Spacer()
                            if editingTemplateID != nil {
                                Button("New Instead") { resetEditor() }
                                    .font(.system(size: 11.5))
                            }
                        }

                        TextField("Template name (e.g. Executive Sync)", text: $nameDraft)
                            .textFieldStyle(.roundedBorder)

                        TextField("Short description", text: $summaryDraft)
                            .textFieldStyle(.roundedBorder)

                        Text("Sections")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)

                        ForEach($sections) { $section in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    TextField("Section title", text: $section.title)
                                        .textFieldStyle(.roundedBorder)

                                    Picker("Kind", selection: $section.kind) {
                                        Text("Overview").tag(MeetingTemplate.SectionKind.overview)
                                        Text("Key Points").tag(MeetingTemplate.SectionKind.keyPoints)
                                        Text("Decisions").tag(MeetingTemplate.SectionKind.decisions)
                                        Text("Actions").tag(MeetingTemplate.SectionKind.actionItems)
                                        Text("Blockers").tag(MeetingTemplate.SectionKind.blockers)
                                        Text("Questions").tag(MeetingTemplate.SectionKind.questions)
                                        Text("Custom").tag(MeetingTemplate.SectionKind.custom)
                                    }
                                    .labelsHidden()
                                    .frame(width: 110)

                                    Button {
                                        sections.removeAll { $0.id == section.id }
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(sections.count <= 1)
                                }

                                TextField("What should AI highlight in this section?", text: $section.guidance)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 11.5))
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(SettingsPalette.mutedCardBackground)
                            )
                        }

                        Button {
                            sections.append(MeetingTemplate.SectionSpec(title: "New Section", guidance: "Details and key takeaways.", kind: .custom))
                        } label: {
                            Label("Add Section", systemImage: "plus")
                                .font(.system(size: 12))
                        }

                        HStack {
                            Spacer()
                            Button(editingTemplateID == nil ? "Save Custom Template" : "Update Template") {
                                saveEditor()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, 6)
                    }
                    .padding(18)
                }
            }
        }
        .frame(width: 720, height: 520)
    }

    private func templateRow(_ template: MeetingTemplate) -> some View {
        Button {
            if !template.isBuiltIn {
                loadIntoEditor(template)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(template.name, systemImage: template.iconName)
                    .font(.system(size: 12.5, weight: .medium))
                Text("\(template.sections.count) sections")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func loadIntoEditor(_ template: MeetingTemplate) {
        editingTemplateID = template.id
        nameDraft = template.name
        summaryDraft = template.summary
        sections = template.sections
    }

    private func resetEditor() {
        editingTemplateID = nil
        nameDraft = ""
        summaryDraft = ""
        sections = [
            MeetingTemplate.SectionSpec(title: "Context & Goals", guidance: "What prompted this discussion.", kind: .overview),
            MeetingTemplate.SectionSpec(title: "Key Decisions", guidance: "Choices confirmed and owners.", kind: .decisions),
            MeetingTemplate.SectionSpec(title: "Next Steps", guidance: "Concrete follow-up actions.", kind: .actionItems),
        ]
    }

    private func saveEditor() {
        if let editingID = editingTemplateID,
           var existing = store.customTemplates.first(where: { $0.id == editingID }) {
            existing.name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            existing.summary = summaryDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            existing.sections = sections
            store.updateCustomTemplate(existing)
        } else {
            store.addTemplate(name: nameDraft, summary: summaryDraft, sections: sections)
        }
        resetEditor()
    }
}

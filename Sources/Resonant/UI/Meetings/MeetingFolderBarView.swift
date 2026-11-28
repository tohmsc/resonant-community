import SwiftUI

enum MeetingListFilter: Equatable, Hashable {
    case all
    case pinned
    case folder(String)
}

/// Compact Granola-style folder rail displayed at the top of the meetings list.
struct MeetingFolderBarView: View {
    @Binding var selection: MeetingListFilter
    let folderStore: MeetingFolderStore
    let meetings: [MeetingEntry]

    @State private var showNewFolderPopover = false
    @State private var newFolderName = ""
    @State private var selectedColorHex = "#5E6AD2"
    @State private var selectedIcon = "folder.fill"
    @State private var renamingFolder: MeetingFolder?
    @State private var renameDraft = ""

    private let colorChoices = ["#5E6AD2", "#0F9D58", "#E37400", "#9334E6", "#D93025", "#0284C7"]
    private let iconChoices = ["folder.fill", "person.2.fill", "hammer.fill", "sparkles", "briefcase.fill", "tag.fill"]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(
                    title: "All",
                    icon: "tray.full",
                    tint: .primary,
                    count: meetings.count,
                    isSelected: selection == .all
                ) {
                    selection = .all
                }

                let pinnedCount = meetings.filter(\.pinned).count
                filterChip(
                    title: "Pinned",
                    icon: "star.fill",
                    tint: SettingsPalette.semanticAmber,
                    count: pinnedCount,
                    isSelected: selection == .pinned
                ) {
                    selection = .pinned
                }

                ForEach(folderStore.folders) { folder in
                    let count = meetings.filter { $0.folderID == folder.id }.count
                    filterChip(
                        title: folder.name,
                        icon: folder.iconName,
                        tint: Color(hex: folder.colorHex) ?? SettingsPalette.infoText,
                        count: count,
                        isSelected: selection == .folder(folder.id)
                    ) {
                        selection = .folder(folder.id)
                    }
                    .contextMenu {
                        Button("Rename Folder…") {
                            renamingFolder = folder
                            renameDraft = folder.name
                        }
                        if !folder.isBuiltIn {
                            Button("Delete Folder", role: .destructive) {
                                if selection == .folder(folder.id) {
                                    selection = .all
                                }
                                folderStore.deleteFolder(id: folder.id)
                            }
                        }
                    }
                }

                Button {
                    newFolderName = ""
                    showNewFolderPopover = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SettingsPalette.mutedCardBackground))
                }
                .buttonStyle(.plain)
                .help("New Folder")
                .popover(isPresented: $showNewFolderPopover) {
                    newFolderPopover
                }
            }
            .padding(.vertical, 2)
        }
        .sheet(item: $renamingFolder) { folder in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Folder")
                    .font(.system(size: 15, weight: .semibold))
                TextField("Folder name", text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { renamingFolder = nil }
                    Button("Save") {
                        folderStore.updateFolder(id: folder.id, name: renameDraft)
                        renamingFolder = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(18)
            .frame(width: 300)
        }
    }

    private func filterChip(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? tint : .secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? SettingsPalette.cardBackground : SettingsPalette.mutedCardBackground)
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
                        isSelected ? tint.opacity(0.45) : SettingsPalette.border.opacity(0.22),
                        lineWidth: isSelected ? 1 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var newFolderPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create Folder")
                .font(.system(size: 13.5, weight: .semibold))

            TextField("e.g. Board Sync, Sprint Planning", text: $newFolderName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { createFolder() }

            HStack(spacing: 8) {
                ForEach(colorChoices, id: \.self) { hex in
                    Button {
                        selectedColorHex = hex
                    } label: {
                        Circle()
                            .fill(Color(hex: hex) ?? .accentColor)
                            .frame(width: 18, height: 18)
                            .overlay(
                                Circle()
                                    .stroke(Color.primary, lineWidth: selectedColorHex == hex ? 2 : 0)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                ForEach(iconChoices, id: \.self) { icon in
                    Button {
                        selectedIcon = icon
                    } label: {
                        Image(systemName: icon)
                            .font(.system(size: 12))
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(selectedIcon == icon ? SettingsPalette.accentFill : SettingsPalette.mutedCardBackground)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { showNewFolderPopover = false }
                Button("Create") { createFolder() }
                    .buttonStyle(.borderedProminent)
                    .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    private func createFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let created = folderStore.addFolder(name: trimmed, iconName: selectedIcon, colorHex: selectedColorHex)
        selection = .folder(created.id)
        showNewFolderPopover = false
    }
}

private extension Color {
    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

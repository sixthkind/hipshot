import SwiftUI

/// The terminal project pill's popover: pick a project, rename one (the pencil
/// on each row), or start a new one. A popover rather than a Menu because a
/// menu row can't hold its own button or a text field.
struct TerminalProjectSwitcher: View {
    @ObservedObject var store: TerminalSessionStore
    /// After a choice: close the popover and give the terminal focus back.
    var onDone: () -> Void

    @State private var editingID: UUID?
    @State private var draft = ""
    @State private var hoveredID: UUID?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(store.projects) { project in
                row(project)
            }
            Divider().padding(.vertical, 4)
            Button {
                store.newProject()
                onDone()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").frame(width: 14)
                    Text("New Project")
                    Spacer(minLength: 8)
                    Text(AppShortcut.newChat.display).foregroundStyle(.tertiary)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(6)
        .frame(width: 250)
    }

    @ViewBuilder
    private func row(_ project: TerminalProject) -> some View {
        let isActive = project.id == store.activeProject?.id
        let isEditing = editingID == project.id
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 14)
                .opacity(isActive ? 1 : 0)
            if isEditing {
                TextField(project.sessions.first?.folderName ?? "Project name", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($fieldFocused)
                    .onSubmit { commit(project) }
                    .onExitCommand { editingID = nil }
                Button { commit(project) } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("Save name (an empty name follows the folder again)")
            } else {
                Text(project.name)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if project.sessions.count > 1 {
                    Text("\(project.sessions.count) tabs")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 6)
                Button {
                    draft = project.name
                    editingID = project.id
                    // After the field exists, or the focus request is lost.
                    DispatchQueue.main.async { fieldFocused = true }
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hoveredID == project.id ? 1 : 0.45)
                .help("Rename project")
            }
        }
        .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.8))
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            isActive ? Color.primary.opacity(0.12)
                : hoveredID == project.id ? Color.primary.opacity(0.06) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isEditing else { return }
            store.selectProject(project.id)
            onDone()
        }
        .onHover { hoveredID = $0 ? project.id : (hoveredID == project.id ? nil : hoveredID) }
    }

    /// Saving the untouched folder name of an auto-named project keeps it
    /// auto-named, so opening the editor and pressing Return changes nothing.
    private func commit(_ project: TerminalProject) {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !(project.customName == nil && trimmed == project.name) {
            store.renameProject(project.id, to: trimmed)
        }
        editingID = nil
    }
}

import SwiftUI

/// The terminal project pill's popover: pick a project, rename one (the pencil
/// on each row), or start a new one. A popover rather than a Menu because a
/// menu row can't hold its own button or a text field.
///
/// Keyboard: ↑/↓ move the cursor (the outlined row) over the projects and the
/// New Project row, ↩ picks it, esc closes. A rename field owns the keys while
/// it is open, then hands them back.
struct TerminalProjectSwitcher: View {
    @ObservedObject var store: TerminalSessionStore
    /// After a choice: close the popover and give the terminal focus back.
    var onDone: () -> Void

    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    @State private var editingID: UUID?
    @State private var draft = ""
    @State private var hoveredID: UUID?
    /// Index into the projects; `store.projects.count` is the New Project row.
    @State private var cursor = 0
    @State private var keyFocusBump = 0
    @FocusState private var fieldFocused: Bool

    private var accent: Color { Theme.color(accentHex) }
    private var newProjectIndex: Int { store.projects.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(store.projects.enumerated()), id: \.element.id) { index, project in
                row(project, index: index)
            }
            Divider().padding(.vertical, 4)
            Button(action: newProject) {
                HStack(spacing: 6) {
                    Image(systemName: "plus").frame(width: 14)
                    Text("New Project")
                    Spacer(minLength: 8)
                    Text(AppShortcut.newChat.display).foregroundStyle(.tertiary)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    cursor == newProjectIndex ? Color.primary.opacity(0.06) : .clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay { cursorOutline(cursor == newProjectIndex) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { if $0 { cursor = newProjectIndex } }
        }
        .padding(6)
        .frame(width: 250)
        .background(
            KeyCaptureView(claimsFocus: true, focusBump: keyFocusBump, onKey: handleKey)
                .frame(width: 1, height: 1)
                .opacity(0)
        )
        .onAppear {
            cursor = store.projects.firstIndex { $0.id == store.activeProject?.id } ?? 0
        }
    }

    private func handleKey(_ key: KeyCaptureView.Key) -> Bool {
        switch key {
        case .up: cursor = max(cursor - 1, 0)
        case .down: cursor = min(cursor + 1, newProjectIndex)
        case .return:
            if store.projects.indices.contains(cursor) {
                store.selectProject(store.projects[cursor].id)
                onDone()
            } else {
                newProject()
            }
        case .escape: onDone()
        case .left, .right: return false
        }
        return true
    }

    private func newProject() {
        store.newProject()
        onDone()
    }

    @ViewBuilder
    private func cursorOutline(_ shown: Bool) -> some View {
        if shown {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(accent.opacity(0.7), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func row(_ project: TerminalProject, index: Int) -> some View {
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
                    .onExitCommand { endEditing() }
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
                : hoveredID == project.id || cursor == index ? Color.primary.opacity(0.06) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay { cursorOutline(cursor == index && !isEditing) }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isEditing else { return }
            store.selectProject(project.id)
            onDone()
        }
        .onHover { inside in
            hoveredID = inside ? project.id : (hoveredID == project.id ? nil : hoveredID)
            if inside { cursor = index }
        }
    }

    /// Saving the untouched folder name of an auto-named project keeps it
    /// auto-named, so opening the editor and pressing Return changes nothing.
    private func commit(_ project: TerminalProject) {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !(project.customName == nil && trimmed == project.name) {
            store.renameProject(project.id, to: trimmed)
        }
        endEditing()
    }

    /// Closes the rename field and gives the arrow keys back to the list.
    private func endEditing() {
        editingID = nil
        keyFocusBump += 1
    }
}

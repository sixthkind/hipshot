import AppKit
import SwiftTerm
import SwiftUI

/// Terminal mode's body: the new-session picker, or the active session.
struct TerminalModeView: View {
    @ObservedObject var store: TerminalSessionStore
    var notchStyle: Bool
    var focusBump: Int
    var onFocusRequest: () -> Void

    var body: some View {
        if store.showingPicker || (store.active == nil && store.usesQuickStart) {
            TerminalPicker(store: store, onFocusRequest: onFocusRequest)
        } else if let session = store.active {
            TerminalSessionView(
                store: store, session: session, notchStyle: notchStyle, focusBump: focusBump
            )
            // A different session is a different view, never a re-pointed one.
            .id(session.id)
        } else {
            // Plain-shell mode between sessions (the shell is started when the
            // panel enters terminal mode, not from here: a view's onAppear can
            // fire while the view is already on its way out).
            Color.clear
        }
    }
}

// MARK: - Session

private struct TerminalSessionView: View {
    @ObservedObject var store: TerminalSessionStore
    @ObservedObject var session: TerminalSession
    var notchStyle: Bool
    var focusBump: Int

    var body: some View {
        ZStack(alignment: .bottom) {
            TerminalHost(session: session, focusBump: focusBump)
            if case .exited(let code) = session.state {
                HStack(spacing: 10) {
                    Text(code.map { $0 == 0 ? "Session ended" : "Session ended (exit \($0))" } ?? "Session ended")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Restart") { store.restart(session) }
                    Button("Close") { store.close(session) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(10)
                .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        // Inset from the panel's rounded corners, the island's shoulders and
        // the resize grip along its bottom edge.
        .padding(.horizontal, 10)
        .padding(.bottom, notchStyle ? 16 : 10)
    }
}

/// Hosts the session's own terminal view. The view is re-parented, never
/// recreated: the process and its screen belong to the session.
private struct TerminalHost: NSViewRepresentable {
    let session: TerminalSession
    var focusBump: Int

    func makeNSView(context: Context) -> TerminalContainer {
        let container = TerminalContainer()
        container.adopt(session.terminalView)
        context.coordinator.lastBump = focusBump
        DispatchQueue.main.async { container.focusTerminal() }
        return container
    }

    func updateNSView(_ container: TerminalContainer, context: Context) {
        container.adopt(session.terminalView)
        if context.coordinator.lastBump != focusBump {
            context.coordinator.lastBump = focusBump
            DispatchQueue.main.async { container.focusTerminal() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var lastBump = 0 }
}

private final class TerminalContainer: NSView {
    private weak var terminal: NSView?

    /// Breathing room between the text and the rounded edge.
    private static let inset = NSSize(width: 10, height: 8)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // The terminal's own background, so the margin reads as part of it.
        layer?.backgroundColor = NSColor(white: 0.05, alpha: 1).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func adopt(_ view: NSView) {
        guard terminal !== view else { return }
        view.removeFromSuperview()
        addSubview(view)
        terminal = view
        needsLayout = true
    }

    override func layout() {
        super.layout()
        terminal?.frame = bounds.insetBy(dx: Self.inset.width, dy: Self.inset.height)
    }

    func focusTerminal() {
        guard let terminal, let window else { return }
        window.makeFirstResponder(terminal)
    }
}

// MARK: - Picker

/// Start a session: pick a folder, then a shell or a quick-start program. A
/// quick-start only types its command into the new shell, so it works for any
/// program and needs no detection — a missing one is the shell's own error.
private struct TerminalPicker: View {
    @ObservedObject var store: TerminalSessionStore
    var onFocusRequest: () -> Void
    @AppStorage("terminalQuickStarts") private var quickStarts = "claude, codex, opencode"
    @State private var folder: URL

    init(store: TerminalSessionStore, onFocusRequest: @escaping () -> Void) {
        self.store = store
        self.onFocusRequest = onFocusRequest
        // The folder of the tab you are in (when that setting is on), else the
        // most recent one.
        let inCurrent = UserDefaults.standard.object(forKey: TerminalSessionStore.newTabInCurrentFolderKey) as? Bool ?? true
        _folder = State(initialValue: inCurrent && store.active != nil
            ? store.newTabFolder()
            : store.recentFolders.first ?? URL(fileURLWithPath: NSHomeDirectory()))
    }

    private var commands: [String] {
        quickStarts.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("New terminal")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if !store.sessions.isEmpty {
                    Button("Back to session") { store.showingPicker = false }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Folder").font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(folderChoices, id: \.path) { url in
                    Button { folder = url } label: {
                        HStack(spacing: 8) {
                            Image(systemName: url.path == folder.path ? "checkmark.circle.fill" : "folder")
                                .frame(width: 16)
                            Text(display(url))
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button("Choose folder…") { chooseFolder() }
                    .controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Start").font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Shell") { store.start(folder: folder) }
                        .keyboardShortcut(.defaultAction)
                    ForEach(commands, id: \.self) { command in
                        Button(command) { store.start(folder: folder, command: command) }
                    }
                }
                .controlSize(.regular)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The selected folder first, then recents.
    private var folderChoices: [URL] {
        var list = [folder]
        for url in store.recentFolders where !list.contains(where: { $0.path == url.path }) {
            list.append(url)
        }
        return Array(list.prefix(6))
    }

    private func display(_ url: URL) -> String {
        let home = NSHomeDirectory()
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.message = "Choose the folder for the new terminal."
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { folder = url }
        onFocusRequest()
    }
}

import AppKit

/// The terminal sessions, shared by every panel presentation. Sessions outlive
/// the panel: closing the panel only hides them.
final class TerminalSessionStore: ObservableObject {
    static let shared = TerminalSessionStore()

    @Published private(set) var sessions: [TerminalSession] = []
    @Published var activeID: UUID?
    /// Show the new-session picker even though sessions exist.
    @Published var showingPicker = false
    @Published private(set) var recentFolders: [URL] = TerminalSessionStore.loadRecents()

    private static let recentsKey = "terminalRecentFolders"
    private static let recentsLimit = 10

    var active: TerminalSession? {
        sessions.first { $0.id == activeID } ?? sessions.last
    }

    /// Quick start (Settings › Terminal): new terminals go through the folder
    /// and program picker instead of opening a plain shell.
    var usesQuickStart: Bool { UserDefaults.standard.bool(forKey: "terminalQuickStartMode") }

    /// What "new terminal" does: the picker with quick start, else a shell in
    /// the home folder.
    func newSession() {
        if usesQuickStart {
            showingPicker = true
        } else {
            start(folder: newTabFolder())
        }
    }

    static let newTabInCurrentFolderKey = "terminalNewTabInCurrentFolder"

    /// Where a new tab starts: the active tab's current folder (Settings ›
    /// Terminal, on by default), else the home folder. A folder deleted since
    /// falls back to home too.
    func newTabFolder() -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let defaults = UserDefaults.standard
        let inCurrent = defaults.object(forKey: Self.newTabInCurrentFolderKey) as? Bool ?? true
        guard inCurrent, let folder = active?.currentFolder else { return home }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? folder : home
    }

    /// Plain-shell mode with nothing running: start the shell.
    func ensureSession() {
        guard active == nil, !usesQuickStart else { return }
        start(folder: URL(fileURLWithPath: NSHomeDirectory()))
    }

    /// Starts a session in `folder`, optionally typing `command` into it.
    @discardableResult
    func start(folder: URL, command: String? = nil) -> TerminalSession {
        let session = TerminalSession(folder: folder, startCommand: command)
        session.onChange = { [weak self] in self?.objectWillChange.send() }
        sessions.append(session)
        activeID = session.id
        showingPicker = false
        remember(folder)
        return session
    }

    /// Replaces an ended session with a fresh one in the same folder.
    func restart(_ session: TerminalSession) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        let fresh = TerminalSession(folder: session.folder, startCommand: session.startCommand)
        fresh.onChange = { [weak self] in self?.objectWillChange.send() }
        sessions[index] = fresh
        activeID = fresh.id
    }

    /// Makes `session` the visible tab (and leaves the new-terminal picker).
    func select(_ session: TerminalSession) {
        activeID = session.id
        showingPicker = false
    }

    func closeActive() {
        if let session = active { close(session) }
    }

    func close(_ session: TerminalSession) {
        session.terminate()
        sessions.removeAll { $0.id == session.id }
        if activeID == session.id { activeID = sessions.last?.id }
    }

    func terminateAll() {
        sessions.forEach { $0.terminate() }
    }

    // MARK: - Recent folders

    private func remember(_ folder: URL) {
        var list = recentFolders.filter { $0.path != folder.path }
        list.insert(folder, at: 0)
        recentFolders = Array(list.prefix(Self.recentsLimit))
        UserDefaults.standard.set(recentFolders.map(\.path), forKey: Self.recentsKey)
    }

    /// Existing folders only: a project deleted since last time is not offered.
    private static func loadRecents() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
        return paths.compactMap { path in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return URL(fileURLWithPath: path)
        }
    }
}

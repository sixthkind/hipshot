import AppKit

/// One collection of terminal tabs. The header's project pill switches
/// between them (⌘B cycles); the tab bar shows the active project's tabs.
struct TerminalProject: Identifiable {
    let id = UUID()
    var sessions: [TerminalSession] = []
    var activeID: UUID?

    var active: TerminalSession? {
        sessions.first { $0.id == activeID } ?? sessions.last
    }

    /// Set by renaming. Once set, the name stops following the terminals.
    var customName: String?

    /// The name the user gave it, else its first tab's folder (live: it
    /// follows that shell's `cd`).
    var name: String { customName ?? sessions.first?.folderName ?? "New project" }
}

/// The terminal sessions, grouped into projects, shared by every panel
/// presentation. Sessions outlive the panel: closing the panel only hides them.
final class TerminalSessionStore: ObservableObject {
    static let shared = TerminalSessionStore()

    @Published private(set) var projects: [TerminalProject] = []
    @Published private(set) var activeProjectID: UUID?
    /// Show the new-session picker even though sessions exist.
    @Published var showingPicker = false
    @Published private(set) var recentFolders: [URL] = TerminalSessionStore.loadRecents()

    private static let recentsKey = "terminalRecentFolders"
    private static let recentsLimit = 10

    private var activeProjectIndex: Int? {
        projects.firstIndex { $0.id == activeProjectID } ?? (projects.isEmpty ? nil : projects.count - 1)
    }

    var activeProject: TerminalProject? { activeProjectIndex.map { projects[$0] } }

    /// The active project's tabs: what the tab bar, ⌘[ / ⌘] and ⌘W act on.
    var sessions: [TerminalSession] { activeProject?.sessions ?? [] }

    /// Every tab in every project.
    var allSessions: [TerminalSession] { projects.flatMap(\.sessions) }

    var active: TerminalSession? { activeProject?.active }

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

    /// Starts a session in `folder` as a new tab of the active project (the
    /// first project, if there is none yet), optionally typing `command` into it.
    @discardableResult
    func start(folder: URL, command: String? = nil) -> TerminalSession {
        let session = TerminalSession(folder: folder, startCommand: command)
        session.onChange = { [weak self] in self?.objectWillChange.send() }
        if activeProjectIndex == nil {
            let project = TerminalProject()
            projects.append(project)
            activeProjectID = project.id
        }
        let index = activeProjectIndex!
        projects[index].sessions.append(session)
        projects[index].activeID = session.id
        activeProjectID = projects[index].id
        showingPicker = false
        remember(folder)
        return session
    }

    /// Replaces an ended session with a fresh one in the same folder and tab.
    func restart(_ session: TerminalSession) {
        guard let (p, s) = location(of: session) else { return }
        let fresh = TerminalSession(folder: session.folder, startCommand: session.startCommand)
        fresh.onChange = { [weak self] in self?.objectWillChange.send() }
        projects[p].sessions[s] = fresh
        projects[p].activeID = fresh.id
    }

    /// Makes `session` the visible tab of its project, and that project the
    /// active one (and leaves the new-terminal picker).
    func select(_ session: TerminalSession) {
        guard let (p, _) = location(of: session) else { return }
        projects[p].activeID = session.id
        activeProjectID = projects[p].id
        showingPicker = false
    }

    func closeActive() {
        if let session = active { close(session) }
    }

    /// Closes a tab. A project whose last tab closes goes away, and the one
    /// before it (or after, for the first) becomes active.
    func close(_ session: TerminalSession) {
        session.terminate()
        guard let (p, _) = location(of: session) else { return }
        projects[p].sessions.removeAll { $0.id == session.id }
        if projects[p].activeID == session.id { projects[p].activeID = projects[p].sessions.last?.id }
        if projects[p].sessions.isEmpty { removeProject(at: p) }
    }

    /// Every open terminal, hidden tabs included, takes a changed font size.
    func applyFontSize() {
        allSessions.forEach { $0.applyFontSize() }
    }

    func terminateAll() {
        allSessions.forEach { $0.terminate() }
    }

    // MARK: - Projects

    /// Starts a new, empty project and its first terminal (the picker with
    /// quick start, else a shell in the home folder — the active tab's folder
    /// belongs to the project being left).
    func newProject() {
        dropEmptyProjects()
        let project = TerminalProject()
        projects.append(project)
        activeProjectID = project.id
        if usesQuickStart {
            showingPicker = true
        } else {
            start(folder: URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    /// Renames a project; an empty name returns it to following its first
    /// tab's folder.
    func renameProject(_ id: UUID, to name: String) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        projects[index].customName = trimmed.isEmpty ? nil : trimmed
    }

    func selectProject(_ id: UUID) {
        guard projects.contains(where: { $0.id == id }) else { return }
        activeProjectID = id
        dropEmptyProjects()
        showingPicker = activeProject?.sessions.isEmpty == true && usesQuickStart
    }

    /// ⌘B: the next (delta 1) or previous project, wrapping around.
    func cycleProject(by delta: Int) {
        dropEmptyProjects()
        guard projects.count > 1, let index = activeProjectIndex else { return }
        selectProject(projects[(index + delta + projects.count) % projects.count].id)
    }

    /// Whether closing `session` would leave no terminals at all, so the
    /// caller should leave terminal mode first (an empty terminal mode starts
    /// a fresh shell for itself).
    func isLastSession(_ session: TerminalSession) -> Bool {
        allSessions.count <= 1 && allSessions.first?.id == session.id
    }

    private func location(of session: TerminalSession) -> (Int, Int)? {
        for (p, project) in projects.enumerated() {
            if let s = project.sessions.firstIndex(where: { $0.id == session.id }) { return (p, s) }
        }
        return nil
    }

    private func removeProject(at index: Int) {
        let wasActive = projects[index].id == activeProjectID
        projects.remove(at: index)
        if wasActive {
            activeProjectID = projects.isEmpty ? nil : projects[max(0, index - 1)].id
        }
    }

    /// A project started from the picker and abandoned before its first tab
    /// opened: only the active one may be empty.
    private func dropEmptyProjects() {
        projects.removeAll { $0.sessions.isEmpty && $0.id != activeProjectID }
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

import AppKit
import SwiftTerm

/// One terminal: the user's login shell running on a pty in a chosen folder.
/// The terminal view and the process belong to the session, not to SwiftUI, so a
/// session keeps running while the panel is hidden and the view is re-parented
/// whenever the panel shows it again.
final class TerminalSession: NSObject, ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    enum State: Equatable {
        case running
        case exited(Int32?)
    }

    let id = UUID()
    let folder: URL
    /// Typed into the shell once it starts (a quick-start such as `claude`).
    let startCommand: String?
    let terminalView: LocalProcessTerminalView
    @Published private(set) var title = ""
    @Published private(set) var state: State = .running
    /// Set by the store: title and state changes must refresh views that only
    /// observe the store (the header pill).
    var onChange: (() -> Void)?

    static let fontSizeKey = "terminalFontSize"
    static let shellKey = "terminalShell"

    /// The folder's name: stable, unlike the title a busy program keeps rewriting.
    var folderName: String {
        folder.path == NSHomeDirectory() ? "~" : folder.lastPathComponent
    }

    init(folder: URL, startCommand: String?) {
        self.folder = folder
        self.startCommand = startCommand
        let size = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.font = NSFont.monospacedSystemFont(ofSize: size > 0 ? CGFloat(size) : 12, weight: .regular)
        view.nativeBackgroundColor = NSColor(white: 0.05, alpha: 1)
        view.nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        self.terminalView = view
        super.init()
        view.processDelegate = self
        start()
    }

    deinit {
        // No delayed escalation from here: a closure holding a weak reference
        // to an object that is being freed is a runtime trap. `close` has
        // already hung the process up (and scheduled the SIGKILL) by now.
        guard state == .running else { return }
        let pid = terminalView.process.shellPid
        guard pid > 0 else { return }
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
    }

    /// The shell to run: the Settings override if it is executable, else $SHELL.
    static func shellPath() -> String {
        let override = (UserDefaults.standard.string(forKey: shellKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) { return override }
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           FileManager.default.isExecutableFile(atPath: shell) { return shell }
        return "/bin/zsh"
    }

    private func start() {
        // A login shell, so PATH setup from the user's profile (Homebrew, nvm,
        // ~/.local/bin) applies even though HipShot was launched from Finder.
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "HipShot"
        // Finder-launched apps carry no locale, and TUIs then draw ASCII.
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        terminalView.startProcess(
            executable: Self.shellPath(),
            args: ["-l", "-i"],
            environment: environment.map { "\($0.key)=\($0.value)" },
            currentDirectory: folder.path
        )
        if let command = startCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty {
            // The pty buffers input until the shell reads it.
            terminalView.send(txt: command + "\r")
        }
    }

    /// Hangs the session up. SIGHUP to the whole process group: an interactive
    /// shell ignores SIGTERM, and the program inside it needs the signal too.
    /// SwiftTerm's own `terminate()` only sends SIGTERM.
    func terminate() {
        guard state == .running else { return }
        let pid = terminalView.process.shellPid
        guard pid > 0 else { return }
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
        // Something that ignores SIGHUP gets killed — but only while the
        // process is still OURS: once it exits, the pid may be reused.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.state == .running else { return }
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        guard title != self.title else { return }
        self.title = title
        onChange?()
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        state = .exited(exitCode)
        onChange?()
    }
}

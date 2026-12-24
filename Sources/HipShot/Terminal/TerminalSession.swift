import AppKit
import Darwin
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

    static let shellKey = "terminalShell"

    /// Where the shell is NOW (it follows `cd`), starting at `folder`.
    @Published private(set) var currentFolder: URL
    private var folderTimer: Timer?

    /// The current folder's own name, not its path: `…/projects/working` reads
    /// "working". The home folder reads "~", like Terminal.
    var folderName: String {
        currentFolder.path == NSHomeDirectory() ? "~" : currentFolder.lastPathComponent
    }

    /// The tab's label: what a running program titles the terminal (an agent
    /// does), and until it does, the current folder.
    var tabLabel: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? folderName : trimmed
    }

    init(folder: URL, startCommand: String?) {
        self.folder = folder
        self.currentFolder = folder
        self.startCommand = startCommand
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.font = Self.font
        view.nativeBackgroundColor = NSColor(white: 0.05, alpha: 1)
        view.nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        // No scroll bar: SwiftTerm's scroller is private, but it is a plain
        // subview and the view lays out correctly with it hidden. Wheel and
        // trackpad scrolling still work.
        for case let scroller as NSScroller in view.subviews { scroller.isHidden = true }
        self.terminalView = view
        super.init()
        view.processDelegate = self
        start()
        // The shell's working directory is read from the OS once a second
        // (a cheap syscall): shells only report it themselves with extra setup.
        folderTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshFolder()
        }
    }

    private static var font: NSFont {
        NSFont.monospacedSystemFont(ofSize: CGFloat(TextSize.terminal), weight: .regular)
    }

    /// Takes the current terminal font size; the view re-fits its columns and
    /// rows and tells the running program.
    func applyFontSize() {
        let font = Self.font
        // Setting the font drops the selection and redraws, so only on a change.
        if terminalView.font.pointSize != font.pointSize { terminalView.font = font }
    }

    /// The shell process's current directory, via proc_pidinfo.
    private func refreshFolder() {
        let pid = terminalView.process.shellPid
        guard pid > 0, state == .running else { return }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard !path.isEmpty, path != currentFolder.path else { return }
        currentFolder = URL(fileURLWithPath: path)
        onChange?()
    }

    deinit {
        folderTimer?.invalidate()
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
        folderTimer?.invalidate()
        state = .exited(exitCode)
        onChange?()
    }
}

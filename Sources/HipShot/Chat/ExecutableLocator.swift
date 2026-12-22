import Foundation

/// Finds a user-installed command-line tool (opencode, claude) the way a
/// Terminal would, even when HipShot was launched from Finder with a tiny PATH.
enum ExecutableLocator {
    /// Order: explicit paths (Settings field, env override), common install
    /// locations, this process's PATH, then the user's login-shell PATH.
    /// May block for seconds (login-shell probe): call only from a dedicated queue.
    static func locate(_ name: String, explicit: [String?], candidates: [String]) -> URL? {
        let paths = (explicit + candidates.map(Optional.some))
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for candidate in paths where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        if let found = search(name, in: ProcessInfo.processInfo.environment["PATH"] ?? "") {
            return found
        }
        return loginShellPATH().flatMap { search(name, in: $0) }
    }

    /// Install directories most tools use, relative to the home folder.
    static func commonCandidates(_ name: String) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.local/bin/\(name)",
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.bun/bin/\(name)",
            "\(home)/.volta/bin/\(name)",
        ]
    }

    private static func search(_ name: String, in path: String) -> URL? {
        path.split(separator: ":")
            .map { URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespaces)).appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Asks the user's login shell for its PATH (version managers set it up in
    /// rc files). A marker line separates the answer from rc-file greetings.
    /// Cached: the probe is slow and the answer rarely changes while running.
    private static func loginShellPATH() -> String? {
        cacheLock.lock()
        if let cachedPATH { cacheLock.unlock(); return cachedPATH }
        cacheLock.unlock()

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "HIPSHOT-LOGIN-PATH:"
        let script = URL(fileURLWithPath: shell).lastPathComponent == "fish"
            ? "echo \(marker)(string join : $PATH)"
            : "echo \(marker)$PATH"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", script]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        do { try process.run() } catch { return nil }

        let collected = LockedData()
        let done = DispatchSemaphore(value: 0)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { done.signal(); return }
            if collected.append(chunk, until: marker) { done.signal() }
        }
        _ = done.wait(timeout: .now() + 10)
        stdout.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }

        guard let path = collected.payload(after: marker) else { return nil }
        cacheLock.lock(); cachedPATH = path; cacheLock.unlock()
        return path
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedPATH: String?

    private final class LockedData: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        /// Returns true once a COMPLETE marker line (newline-terminated) is present.
        func append(_ chunk: Data, until marker: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            data.append(chunk)
            return completeLine(marker) != nil
        }
        func payload(after marker: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            if let line = completeLine(marker) { return line }
            let text = String(decoding: data, as: UTF8.self)
            guard let range = text.range(of: marker, options: .backwards) else { return nil }
            return String(text[range.upperBound...])
        }
        private func completeLine(_ marker: String) -> String? {
            let text = String(decoding: data, as: UTF8.self)
            guard let range = text.range(of: marker, options: .backwards) else { return nil }
            let tail = text[range.upperBound...]
            guard let newline = tail.firstIndex(of: "\n") else { return nil }
            return String(tail[..<newline])
        }
    }
}

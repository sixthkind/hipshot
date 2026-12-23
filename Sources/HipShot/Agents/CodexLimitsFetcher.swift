import Foundation

/// Reads the Codex plan's usage windows live, by asking the user's own Codex
/// CLI (`codex app-server`, JSON-RPC over stdio) for `account/rateLimits/read`.
/// The CLI already holds the sign-in, so HipShot touches no credentials.
///
/// Codex writes its limits into the session log only while a session runs,
/// so the log goes stale: usage from the web, another Mac, or HipShot's own
/// ephemeral Codex chats never reaches it. This read is current; the log's
/// reading is kept only until this one succeeds.
enum CodexLimitsFetcher {
    enum Outcome {
        case limits(AgentLimits)
        /// Not installed, not signed in, too old, or no plan limits: try later.
        case unavailable
    }

    /// Blocks for up to ~20s: call from a background queue.
    static func fetch(now: Date = Date()) -> Outcome {
        guard let executable = CodexAppServerClient.executableURL() else { return .unavailable }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-c", "mcp_servers={}", "app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                               environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .unavailable }
        defer {
            try? stdin.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        func send(_ message: [String: Any]) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
            data.append(0x0A)
            do { try stdin.fileHandleForWriting.write(contentsOf: data) } catch { return false }
            return true
        }

        let lines = LineQueue()
        let reader = stdout.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { lines.finish(); return }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    lines.push(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
        }

        let deadline = Date().addingTimeInterval(20)
        func result(of id: Int) -> [String: Any]? {
            while let line = lines.pop(until: deadline) {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      (object["id"] as? NSNumber)?.intValue == id else { continue }
                return object["result"] as? [String: Any]
            }
            return nil
        }

        guard send(["id": 1, "method": "initialize",
                    "params": ["clientInfo": ["name": "hipshot", "title": "HipShot", "version": "1.0.0"]]]),
              result(of: 1) != nil,
              send(["method": "initialized", "params": [String: Any]()]),
              send(["id": 2, "method": "account/rateLimits/read", "params": ["excludeResetCreditDetails": true]]),
              let response = result(of: 2) else { return .unavailable }

        let snapshot = (response["rateLimitsByLimitId"] as? [String: Any])?["codex"] ?? response["rateLimits"]
        guard let limits = parse(snapshot, observed: now) else { return .unavailable }
        return .limits(limits)
    }

    /// The app-server's camelCase snapshot, in the log's shape, read by the
    /// same code as the log (CodexLogReader.rateLimits).
    static func parse(_ value: Any?, observed: Date) -> AgentLimits? {
        guard let snapshot = value as? [String: Any] else { return nil }
        var shaped: [String: Any] = [:]
        if let id = snapshot["limitId"] { shaped["limit_id"] = id }
        if let plan = snapshot["planType"] { shaped["plan_type"] = plan }
        for slot in ["primary", "secondary"] {
            guard let w = snapshot[slot] as? [String: Any] else { continue }
            var window: [String: Any] = [:]
            window["used_percent"] = w["usedPercent"]
            window["window_minutes"] = w["windowDurationMins"]
            window["resets_at"] = w["resetsAt"]
            shaped[slot] = window
        }
        return CodexLogReader.rateLimits(shaped, observed: observed)
    }
}

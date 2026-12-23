import Foundation

/// Reads the Claude plan's usage windows (5-hour, weekly) by asking the
/// user's own Claude Code CLI over its stream-json control protocol: the CLI
/// already holds the sign-in, so HipShot touches no credentials. The child is
/// started with no tools, no MCP servers, no settings sources and hooks off,
/// sends `initialize` then `get_usage`, and is ended as soon as it answers.
///
/// Fallback: the Claude desktop app's own usage history, when it is recent.
enum ClaudeLimitsFetcher {
    enum Outcome {
        case limits(AgentLimits)
        /// Not installed, not signed in, too old, or no plan limits: try later.
        case unavailable
    }

    /// Blocks for up to ~20s: call from a background queue.
    static func fetch(now: Date = Date()) -> Outcome {
        if let limits = viaCLI(now: now) { return .limits(limits) }
        if let limits = viaDesktopHistory(now: now) { return .limits(limits) }
        return .unavailable
    }

    private static func viaCLI(now: Date) -> AgentLimits? {
        guard let executable = ClaudeCodeClient.executableURL() else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json", "--verbose",
            "--no-session-persistence",
            "--tools", "",
            "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
            "--setting-sources", "",
            "--settings", #"{"disableAllHooks":true,"autoMemoryEnabled":false}"#,
        ]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        defer {
            try? stdin.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        func send(_ id: String, _ request: [String: Any]) -> Bool {
            let message: [String: Any] = ["type": "control_request", "request_id": id, "request": request]
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
            data.append(0x0A)
            do { try stdin.fileHandleForWriting.write(contentsOf: data) } catch { return false }
            return true
        }

        // Reads stdout lines on a helper thread so a silent CLI can time out.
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
        func answer(to id: String) -> [String: Any]? {
            while let line = lines.pop(until: deadline) {
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      object["type"] as? String == "control_response",
                      let response = object["response"] as? [String: Any],
                      response["request_id"] as? String == id else { continue }
                guard response["subtype"] as? String == "success" else { return nil }
                return response["response"] as? [String: Any] ?? [:]
            }
            return nil
        }

        guard send("initialize", ["subtype": "initialize"]), answer(to: "initialize") != nil,
              send("usage", ["subtype": "get_usage", "skip_behaviors": true]),
              let usage = answer(to: "usage"),
              usage["rate_limits_available"] as? Bool == true,
              let limits = usage["rate_limits"] as? [String: Any] else { return nil }

        let spec: [(String, AgentLimitWindow.Span, Int, String?)] = [
            ("five_hour", .session, 300, nil),
            ("seven_day", .weekly, 10_080, nil),
            ("seven_day_opus", .weekly, 10_080, "Opus"),
            ("seven_day_sonnet", .weekly, 10_080, "Sonnet"),
        ]
        let windows: [AgentLimitWindow] = spec.compactMap { key, span, minutes, scope in
            guard let w = limits[key] as? [String: Any],
                  let n = w["utilization"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let resets = AgentTimestamp.parse(any: w["resets_at"])
            // A window that renewed before this reading says nothing about now.
            if let resets, resets <= now { return nil }
            return AgentLimitWindow(id: "claude.\(key)", span: span, minutes: minutes,
                                    usedPercent: min(100, max(0, n.doubleValue)), resetsAt: resets, scope: scope)
        }
        guard !windows.isEmpty else { return nil }
        return AgentLimits(windows: windows, plan: planName(), observed: now)
    }

    /// `~/Library/Application Support/Claude/plan-usage-history.json`:
    /// percentages only (no reset times). Used when under 30 minutes old.
    private static func viaDesktopHistory(now: Date) -> AgentLimits? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Claude/plan-usage-history.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = object["samples"] as? [[String: Any]] else { return nil }
        for sample in samples.reversed() {
            guard let at = AgentTimestamp.parse(any: sample["t"]), now.timeIntervalSince(at) < 1800,
                  let u = sample["u"] as? [String: Any], !u.isEmpty else { continue }
            var windows: [AgentLimitWindow] = []
            if let fh = (u["fh"] as? NSNumber)?.doubleValue {
                windows.append(AgentLimitWindow(id: "claude.five_hour", span: .session, minutes: 300, usedPercent: fh))
            }
            if let sd = (u["sd"] as? NSNumber)?.doubleValue {
                windows.append(AgentLimitWindow(id: "claude.seven_day", span: .weekly, minutes: 10_080, usedPercent: sd))
            }
            return windows.isEmpty ? nil : AgentLimits(windows: windows, plan: planName(), observed: at)
        }
        return nil
    }

    /// The plan name from Claude Code's account record, when it says.
    private static func planName() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = object["oauthAccount"] as? [String: Any] else { return nil }
        let tier = ((account["organizationRateLimitTier"] as? String) ?? (account["organizationType"] as? String) ?? "").lowercased()
        if tier.contains("max") { return tier.contains("20") ? "Max 20×" : "Max" }
        if tier.contains("pro") { return "Pro" }
        if tier.contains("team") { return "Team" }
        if tier.contains("enterprise") { return "Enterprise" }
        return nil
    }
}

/// A tiny blocking line queue between a CLI's stdout reader and the
/// conversation with it (Claude and Codex limits).
final class LineQueue: @unchecked Sendable {
    private var items: [Data] = []
    private var done = false
    private let condition = NSCondition()

    func push(_ line: Data) {
        condition.lock(); items.append(line); condition.signal(); condition.unlock()
    }

    func finish() {
        condition.lock(); done = true; condition.broadcast(); condition.unlock()
    }

    func pop(until deadline: Date) -> Data? {
        condition.lock(); defer { condition.unlock() }
        while items.isEmpty && !done {
            if !condition.wait(until: deadline) { return nil }
        }
        return items.isEmpty ? nil : items.removeFirst()
    }
}

import Foundation

/// Readiness of the user's own OpenCode installation. HipShot never installs,
/// updates or authenticates OpenCode; it only starts `opencode acp`.
enum OpenCodeStatus: Equatable {
    case unknown
    case checking
    case ready(modelCount: Int)
    case missing
    case notSignedIn
    case failed(String)
}

/// Local adapter for the installed OpenCode, spoken to over ACP (Agent Client
/// Protocol: newline-delimited JSON-RPC on stdio) via `opencode acp`.
///
/// OpenCode is a full coding agent whose default agent runs shell commands with
/// no prompt (verified), so this provider is a chat transport only if the
/// session is switched to `chatAgentName` — an agent injected through the
/// `OPENCODE_CONFIG_CONTENT` environment variable (nothing is written to the
/// user's OpenCode config) whose permissions deny every tool. The switch is
/// VERIFIED from the `session/set_config_option` response before any prompt is
/// sent: if it did not take, the turn aborts rather than run with tools.
///
/// Each turn spawns a fresh process (like the Codex adapter), so history is
/// inlined into the prompt as transcript text instead of loaded from a session.
enum OpenCodeACPClient {
    static let executablePathKey = "openCodeExecutablePath"
    static let chatAgentName = "hipshot-chat"
    /// The three model groups Settings can switch on, each a UserDefaults key.
    /// Go (`opencode-go/…`, the subscription) and Free (`opencode/…-free`) are on
    /// by default; Paid (every other `opencode/…` model, billed to the user's
    /// OpenCode balance) is off. Providers the user set up inside OpenCode
    /// (Ollama, their own API keys) are never offered: they aren't OpenCode's.
    enum ModelGroup: String, CaseIterable, Sendable {
        case go, free, paid

        var defaultsKey: String { "openCodeModels.\(rawValue)" }
        var enabledByDefault: Bool { self != .paid }
        var isEnabled: Bool {
            UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? enabledByDefault
        }

        static func of(_ model: String) -> ModelGroup? {
            if model.hasPrefix("opencode-go/") { return .go }
            guard model.hasPrefix("opencode/") else { return nil }
            return model.hasSuffix("-free") ? .free : .paid
        }
    }

    static func isOffered(_ model: String) -> Bool {
        ModelGroup.of(model)?.isEnabled ?? false
    }

    struct Inspection: Sendable {
        var models: [String]
        var defaultModel: String?
    }

    struct ClientError: LocalizedError, Sendable {
        enum Reason: Sendable { case missing, notSignedIn, protocolFailure }
        let message: String
        var reason: Reason = .protocolFailure
        var errorDescription: String? { message }
    }

    private static let missingMessage = "OpenCode is not installed or HipShot cannot find it. Install OpenCode yourself and run `opencode auth login`. If it is already installed, run `which opencode` in Terminal and paste the result into the OpenCode path field in Settings → Providers."
    private static let notSignedInMessage = "OpenCode offers no models in the groups you turned on. For Go models, run `opencode auth login` in Terminal and add your OpenCode Go subscription; for paid models, add credit to your OpenCode account."

    // MARK: - Executable lookup

    /// May block for seconds (login-shell probe): call only from a dedicated queue.
    static func executableURL() -> URL? {
        let defaultsPath = UserDefaults.standard.string(forKey: executablePathKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let environmentPath = ProcessInfo.processInfo.environment["HIPSHOT_OPENCODE_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            defaultsPath,
            environmentPath,
            "/opt/homebrew/bin/opencode",
            "/usr/local/bin/opencode",
            "\(home)/.opencode/bin/opencode",
            "\(home)/.local/bin/opencode",
            "\(home)/.npm-global/bin/opencode",
            "\(home)/.bun/bin/opencode",
            "\(home)/.volta/bin/opencode",
        ].compactMap { $0 }.filter { !$0.isEmpty }
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appending(path: "opencode")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return loginShellURL()
    }

    /// Last resort for Finder-launched apps with a small PATH: ask the user's
    /// login shell for its PATH (version managers set it up in rc files) and
    /// search that. A marker line separates the answer from rc-file greetings.
    private static func loginShellURL() -> URL? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "HIPSHOT-OPENCODE-PATH:"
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
        return path.split(separator: ":")
            .map { $0.trimmingCharacters(in: .whitespaces) + "/opencode" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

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

    // MARK: - Inspect (status + model list)

    static func inspect() async throws -> Inspection {
        let holder = Holder()
        return try await withThrowingTaskGroup(of: Inspection.self) { group in
            group.addTask(priority: .userInitiated) {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation {
                        (continuation: CheckedContinuation<Inspection, Error>) in
                        // Blocking pipe reads stay off Swift's cooperative pool.
                        DispatchQueue(
                            label: "com.sixthkind.hipshot.opencode.inspect.\(UUID().uuidString)",
                            qos: .userInitiated
                        ).async {
                            continuation.resume(with: Result { try inspectBlocking(holder: holder) })
                        }
                    }
                } onCancel: { holder.stop() }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                holder.stop()
                throw ClientError(message: "OpenCode did not answer within 30 seconds. Update OpenCode and check its login, then try again.")
            }
            defer { group.cancelAll(); holder.stop() }
            guard let first = try await group.next() else {
                throw ClientError(message: "OpenCode check ended unexpectedly.")
            }
            return first
        }
    }

    private static func inspectBlocking(holder: Holder) throws -> Inspection {
        guard let executable = executableURL() else {
            throw ClientError(message: missingMessage, reason: .missing)
        }
        let session = try ACPProcess(executable: executable)
        holder.set(session)
        defer { session.stop() }
        let opened = try openSession(session)
        // A check never prompts, so no observer can be waiting on this session to
        // finish: delete it now rather than leaving an empty one per check.
        defer { _ = try? session.call("session/delete", ["sessionId": opened.sessionID]) }
        guard ModelGroup.allCases.contains(where: \.isEnabled) else {
            throw ClientError(message: "All OpenCode model groups are turned off. Turn on Go, Free or Paid models in Settings → Providers → OpenCode.")
        }
        let models = opened.models.filter(isOffered)
        guard !models.isEmpty else {
            throw ClientError(message: notSignedInMessage, reason: .notSignedIn)
        }
        // OpenCode remembers its last-used model, which may be a free one that has
        // since hit its limit. Prefer a Go model as the default; free ones are an
        // explicit pick from the model menu.
        // "-contributor" models need a privacy opt-in (they train on requests), so
        // they are never the automatic pick.
        // Prefer the subscription, then free, then paid, never a "-contributor"
        // model (those need a privacy opt-in).
        let usable = models.filter { !$0.contains("contributor") }
        var ranked: [String] = []
        for group in [ModelGroup.go, .free, .paid] {
            ranked += usable.filter { ModelGroup.of($0) == group }
        }
        // Keep OpenCode's current model only if it is in the best group on offer.
        var current: String?
        if let model = opened.currentModel, ranked.contains(model),
           let best = ranked.first, ModelGroup.of(model) == ModelGroup.of(best) {
            current = model
        }
        return Inspection(models: models, defaultModel: current ?? ranked.first ?? models.first)
    }

    // MARK: - Turn

    static func run(
        history: [OpenAIChatClient.WireMessage],
        config: ProviderConfig,
        webSearch: Bool = false,
        executableOverride: URL? = nil,
        inactivityTimeout: TimeInterval = 300
    ) -> AsyncStream<ChatStreamEvent> {
        AsyncStream { continuation in
            let holder = Holder()
            let queue = DispatchQueue(
                label: "com.sixthkind.hipshot.opencode.turn.\(UUID().uuidString)",
                qos: .userInitiated
            )
            queue.async {
                runTurn(
                    history: history, config: config, webSearch: webSearch,
                    executableOverride: executableOverride,
                    inactivityTimeout: max(inactivityTimeout, 0.05),
                    holder: holder, continuation: continuation
                )
                holder.stop()
                continuation.finish()
            }
            continuation.onTermination = { _ in holder.stop() }
        }
    }

    private static func runTurn(
        history: [OpenAIChatClient.WireMessage],
        config: ProviderConfig,
        webSearch: Bool,
        executableOverride: URL?,
        inactivityTimeout: TimeInterval,
        holder: Holder,
        continuation: AsyncStream<ChatStreamEvent>.Continuation
    ) {
        do {
            continuation.yield(.status("Starting OpenCode…"))
            guard let executable = executableOverride ?? executableURL() else {
                throw ClientError(message: missingMessage, reason: .missing)
            }
            try holder.checkCancellation()
            let session = try ACPProcess(executable: executable, webSearch: webSearch, inactivityTimeout: inactivityTimeout)
            holder.set(session)
            defer { session.stop() }
            let opened = try openSession(session)
            defer { close(opened.sessionID, in: session) }
            try holder.checkCancellation()

            if opened.currentModel != config.model {
                let result = try session.call("session/set_config_option", [
                    "sessionId": opened.sessionID, "configId": "model", "value": config.model,
                ])
                guard configValue("model", in: result) == config.model else {
                    throw ClientError(message: "OpenCode would not switch to \(config.model). Check the model name with `opencode models`.")
                }
            }

            continuation.yield(.status("Waiting for \(config.model)…"))
            let prompt = promptText(from: history)
            let promptID = try session.beginRequest("session/prompt", [
                "sessionId": opened.sessionID,
                "prompt": [["type": "text", "text": prompt]],
            ])

            var answer = ""
            var thoughts = ""
            var searchedCalls = Set<String>()
            while let message = try session.nextMessage() {
                try holder.checkCancellation()
                if let id = message["id"] as? Int, id == promptID, message["method"] == nil {
                    if let error = message["error"] as? [String: Any] {
                        continuation.yield(.error(errorText(error)))
                    } else if answer.isEmpty {
                        let reason = (message["result"] as? [String: Any])?["stopReason"] as? String ?? "unknown"
                        continuation.yield(.error("OpenCode ended the turn without a reply (\(reason))."))
                    } else {
                        continuation.yield(.done(answer))
                    }
                    return
                }
                // Anything the agent asks of the client (permissions, files,
                // terminals) is refused: this provider is chat only.
                if message["method"] != nil, message["id"] != nil {
                    try session.refuse(message)
                    continue
                }
                guard message["method"] as? String == "session/update",
                      let update = (message["params"] as? [String: Any])?["update"] as? [String: Any],
                      let kind = update["sessionUpdate"] as? String
                else { continue }
                switch kind {
                case "agent_message_chunk":
                    guard let text = (update["content"] as? [String: Any])?["text"] as? String else { continue }
                    answer += text
                    continuation.yield(.partial(answer))
                case "agent_thought_chunk":
                    guard let text = (update["content"] as? [String: Any])?["text"] as? String else { continue }
                    thoughts += text
                    continuation.yield(.reasoning(thoughts))
                case "tool_call", "tool_call_update":
                    // One transcript row per search, labeled once the query is
                    // known: the opening event carries an empty input and the
                    // query arrives (repeatedly) in later updates.
                    guard update["name"] as? String == "websearch" || update["title"] as? String == "websearch",
                          let callID = update["toolCallId"] as? String,
                          !searchedCalls.contains(callID),
                          let query = (update["rawInput"] as? [String: Any])?["query"] as? String,
                          !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { continue }
                    searchedCalls.insert(callID)
                    continuation.yield(.activity("OpenCode searched the web: \(query.trimmingCharacters(in: .whitespacesAndNewlines))"))
                default:
                    break
                }
            }
            if session.timedOut {
                continuation.yield(.error("OpenCode stopped responding for \(Int(inactivityTimeout)) seconds and was stopped."))
            } else if !holder.isStopped {
                continuation.yield(.error("OpenCode exited before the response completed. Update OpenCode and try again."))
            }
        } catch is CancellationError {
            return
        } catch let error as ClientError {
            if !holder.isStopped { continuation.yield(.error(error.message)) }
        } catch {
            if !holder.isStopped { continuation.yield(.error("OpenCode failed: \(error.localizedDescription)")) }
        }
    }

    // MARK: - Shared session setup

    private struct OpenedSession {
        var sessionID: String
        var models: [String]
        var currentModel: String?
    }

    /// initialize → session/new → switch to the tool-less chat agent (verified).
    private static func openSession(_ session: ACPProcess) throws -> OpenedSession {
        _ = try session.call("initialize", [
            "protocolVersion": 1,
            "clientCapabilities": [String: Any](),
            "clientInfo": ["name": "hipshot", "title": "HipShot", "version": "1.0.0"],
        ])
        let cwd = try sandboxDirectory().path
        sweepStale(cwd: cwd, in: session)
        let created = try session.call("session/new", [
            "cwd": cwd,
            "mcpServers": [Any](),
        ])
        guard let sessionID = created["sessionId"] as? String else {
            throw ClientError(message: "OpenCode returned an invalid session/new response.")
        }
        let switched = try session.call("session/set_config_option", [
            "sessionId": sessionID, "configId": "mode", "value": chatAgentName,
        ])
        // Safety gate: never talk to the model unless the tool-less agent is live.
        guard configValue("mode", in: switched) == chatAgentName else {
            throw ClientError(message: "OpenCode did not switch to HipShot's chat-only mode, so the request was blocked. Update OpenCode and try again.")
        }
        let options = (created["configOptions"] as? [[String: Any]]) ?? []
        let model = options.first { $0["id"] as? String == "model" }
        let models = ((model?["options"] as? [[String: Any]]) ?? []).compactMap { $0["value"] as? String }
        return OpenedSession(
            sessionID: sessionID, models: models,
            currentModel: model?["currentValue"] as? String
        )
    }

    /// Marks the session finished without deleting it. Deleting right after the
    /// reply removed the completion rows before observers of OpenCode's database
    /// (e.g. Vorssaint's agent tracker) saw them, so they showed the turn as
    /// ongoing forever. Cleanup is `sweepStale`'s job, later. Best effort.
    private static func close(_ sessionID: String, in session: ACPProcess) {
        _ = try? session.call("session/close", ["sessionId": sessionID])
    }

    /// How old a sandbox session must be before a later turn deletes it.
    /// Long enough for observers to see it finish, and a still-streaming turn
    /// keeps updating its session, so another chat's live turn is never swept.
    static let sweepAge: TimeInterval = 600
    /// Test hook: the smoke harness sets 0 to check the sweep without waiting.
    nonisolated(unsafe) static var sweepAgeOverride: TimeInterval?

    /// Deletes this sandbox's sessions last updated before the cutoff. Every
    /// session in that folder is HipShot's (it is HipShot's private cwd), so this
    /// also cleans up after Stop, timeouts and crashes. Failures are ignored:
    /// cleanup must never block a turn.
    private static func sweepStale(cwd: String, in session: ACPProcess) {
        let cutoff = Date().addingTimeInterval(-(sweepAgeOverride ?? sweepAge))
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var stale: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            var params: [String: Any] = ["cwd": cwd]
            if let cursor { params["cursor"] = cursor }
            guard let result = try? session.call("session/list", params) else { return }
            for entry in (result["sessions"] as? [[String: Any]]) ?? [] {
                guard let id = entry["sessionId"] as? String,
                      entry["cwd"] as? String == cwd,
                      let stamp = entry["updatedAt"] as? String,
                      let updated = precise.date(from: stamp) ?? plain.date(from: stamp),
                      updated < cutoff
                else { continue }
                stale.append(id)
            }
            cursor = result["nextCursor"] as? String
            pages += 1
        } while cursor != nil && pages < 20
        for id in stale {
            _ = try? session.call("session/delete", ["sessionId": id])
        }
    }

    private static func configValue(_ id: String, in result: [String: Any]) -> String? {
        ((result["configOptions"] as? [[String: Any]]) ?? [])
            .first { $0["id"] as? String == id }?["currentValue"] as? String
    }

    /// Empty scratch directory used as the session cwd, so even a misbehaving
    /// agent has nothing of the user's in reach.
    private static func sandboxDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = support.appending(path: "\(AppPaths.supportFolderName)/opencode-sandbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// The injected config: one primary agent that denies every tool. Pass via
    /// the environment so the user's own OpenCode config is never modified.
    /// With the globe on, `websearch` is the ONE tool allowed. It is hosted (runs
    /// on OpenCode's backend, not on this machine), unlike `webfetch`, which
    /// fetches from the user's machine and could reach localhost or the LAN, so
    /// that stays denied. Permissions must be `allow`, not `ask`: HipShot refuses
    /// every request the agent makes of it.
    fileprivate static func configContent(webSearch: Bool) -> String {
        var permission: [String: String] = ["*": "deny"]
        if webSearch { permission["websearch"] = "allow" }
        let prompt = webSearch
            ? "You are a plain chat assistant inside HipShot. Your only tool is web search: use it when the question needs current or external information. You cannot read files, run commands or open pages; do not claim to. Answer from the conversation and search results."
            : "You are a plain chat assistant inside HipShot. You have no tools: do not claim to read files, run commands or browse. Answer from the conversation."
        let config: [String: Any] = [
            "agent": [chatAgentName: [
                "mode": "primary",
                "description": "HipShot chat only",
                "prompt": prompt,
                "permission": permission,
            ]],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: config)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// One prompt carrying the system prompt, the earlier turns and the new
    /// message, since a fresh process has no memory of the conversation.
    private static func promptText(from history: [OpenAIChatClient.WireMessage]) -> String {
        func text(_ message: OpenAIChatClient.WireMessage) -> String {
            switch message.content {
            case .text(let value): return value
            case .parts(let parts): return parts.compactMap(\.text).joined(separator: "\n")
            case nil: return ""
            }
        }
        let system = history.first { $0.role == "system" }.map(text)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let turns = history.filter { $0.role == "user" || $0.role == "assistant" }
        guard let last = turns.last else { return system }
        let prior = turns.dropLast().map { "\($0.role == "user" ? "User" : "Assistant"): \(text($0))" }
        var sections: [String] = []
        if !system.isEmpty { sections.append("Instructions:\n\(system)") }
        if !prior.isEmpty { sections.append("Conversation so far:\n" + prior.joined(separator: "\n\n")) }
        sections.append(prior.isEmpty && system.isEmpty ? text(last) : "Current message from the user (reply to this):\n\(text(last))")
        return sections.joined(separator: "\n\n")
    }

    private static func errorText(_ error: [String: Any]) -> String {
        let message = error["message"] as? String ?? "unknown error"
        return "OpenCode error: \(message)"
    }

    // MARK: - Process plumbing

    /// Lets the cancel path (Stop button, stream teardown) reach the live child.
    private final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var session: ACPProcess?
        private var stopped = false

        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

        func set(_ session: ACPProcess) {
            lock.lock()
            if stopped { lock.unlock(); session.stop() } else { self.session = session; lock.unlock() }
        }
        func stop() {
            lock.lock()
            let active = session
            session = nil
            stopped = true
            lock.unlock()
            active?.stop()
        }
        func checkCancellation() throws {
            if isStopped { throw CancellationError() }
        }
    }

    /// One `opencode acp` child speaking newline-delimited JSON-RPC. Blocking by
    /// design: always used from a dedicated dispatch queue.
    private final class ACPProcess: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let errorOutput = Pipe()
        private let lock = NSLock()
        private var stopped = false
        private var didTimeOut = false
        private var lastActivity = DispatchTime.now().uptimeNanoseconds
        private var readBuffer = Data()
        private var buffered: [[String: Any]] = []
        private var nextID = 1
        private var stderrTail = Data()
        private var timer: DispatchSourceTimer?

        var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return didTimeOut }

        /// A write to a terminated child must throw, not SIGPIPE the whole app.
        private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

        init(executable: URL, webSearch: Bool = false, inactivityTimeout: TimeInterval? = nil) throws {
            _ = ACPProcess.ignoreSIGPIPE
            process.executableURL = executable
            process.arguments = ["acp"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errorOutput
            var environment = ProcessInfo.processInfo.environment
            let directory = executable.deletingLastPathComponent().path
            environment["PATH"] = [directory, "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin"]
                .joined(separator: ":")
            environment["OPENCODE_CONFIG_CONTENT"] = OpenCodeACPClient.configContent(webSearch: webSearch)
            process.environment = environment
            do { try process.run() } catch {
                throw ClientError(message: "Couldn't start OpenCode at \(executable.path): \(error.localizedDescription)")
            }
            errorOutput.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                self?.appendStderr(data)
            }
            if let inactivityTimeout { startWatchdog(inactivityTimeout) }
        }

        private func startWatchdog(_ timeout: TimeInterval) {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.sixthkind.hipshot.opencode.watchdog"))
            let interval = max(0.05, min(timeout / 4, 5))
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let idle = Double(DispatchTime.now().uptimeNanoseconds - self.lastActivity) / 1_000_000_000
                let expired = !self.stopped && idle >= timeout
                if expired { self.didTimeOut = true }
                self.lock.unlock()
                if expired { self.stop() }
            }
            self.timer = timer
            timer.resume()
        }

        func stop() {
            lock.lock()
            guard !stopped else { lock.unlock(); return }
            stopped = true
            lock.unlock()
            timer?.cancel()
            // Terminating closes the child's pipes, which also wakes a blocked read.
            if process.isRunning { process.terminate() }
            errorOutput.fileHandleForReading.readabilityHandler = nil
        }

        /// Request/response where unrelated notifications are buffered for later.
        func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
            let id = try beginRequest(method, params)
            while let message = try readMessage() {
                if message["id"] as? Int == id, message["method"] == nil {
                    if let error = message["error"] as? [String: Any] {
                        throw ClientError(message: OpenCodeACPClient.errorText(error) + stderrSuffix())
                    }
                    return (message["result"] as? [String: Any]) ?? [:]
                }
                buffered.append(message)
            }
            throw ClientError(message: "OpenCode exited while waiting for \(method). Make sure your OpenCode installation is current.\(stderrSuffix())")
        }

        func beginRequest(_ method: String, _ params: [String: Any]) throws -> Int {
            let id = nextID
            nextID += 1
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            return id
        }

        func nextMessage() throws -> [String: Any]? {
            if !buffered.isEmpty { return buffered.removeFirst() }
            return try readMessage()
        }

        /// Reply "unsupported" to an agent-initiated request (permission, fs, terminal).
        func refuse(_ request: [String: Any]) throws {
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": request["id"] as Any]
            if request["method"] as? String == "session/request_permission" {
                reply["result"] = ["outcome": ["outcome": "cancelled"]]
            } else {
                reply["error"] = ["code": -32601, "message": "HipShot is a chat-only client"]
            }
            try send(reply)
        }

        private func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(0x0A)
            lock.lock(); let alreadyStopped = stopped; lock.unlock()
            guard !alreadyStopped else { throw CancellationError() }
            try input.fileHandleForWriting.write(contentsOf: data)
        }

        private func readMessage() throws -> [String: Any]? {
            while true {
                if let newline = readBuffer.firstIndex(of: 0x0A) {
                    let line = readBuffer[..<newline]
                    readBuffer.removeSubrange(...newline)
                    guard !line.isEmpty else { continue }
                    guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                        // OpenCode may print non-protocol text; ignore it rather than fail.
                        continue
                    }
                    lock.lock(); lastActivity = DispatchTime.now().uptimeNanoseconds; lock.unlock()
                    return object
                }
                // availableData returns as soon as ANY bytes arrive (read(upToCount:)
                // would wait for the full count on a pipe and deadlock).
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { return nil }
                readBuffer.append(chunk)
            }
        }

        private func appendStderr(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            stderrTail.append(data)
            if stderrTail.count > 4_096 { stderrTail.removeFirst(stderrTail.count - 4_096) }
        }

        private func stderrSuffix() -> String {
            lock.lock(); defer { lock.unlock() }
            let text = String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "" : " OpenCode said: \(text)"
        }
    }
}

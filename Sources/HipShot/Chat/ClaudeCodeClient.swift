import Foundation

/// Readiness of the user's own Claude Code installation. HipShot never
/// installs, updates or signs in to Claude Code; it only starts `claude -p`.
enum ClaudeCodeStatus: Equatable {
    case unknown
    case checking
    case ready(detail: String?)
    case missing
    case notSignedIn
    case failed(String)
}

/// Local adapter for the installed Claude Code, run in its documented headless
/// mode (`claude -p --output-format stream-json`), one process per turn.
///
/// Claude Code is a coding agent, so it is made a chat transport by flags, and
/// the result is VERIFIED before any reply is used:
/// - `--tools ""` (or `WebSearch` alone with the globe on) removes the shell,
///   file and page-fetch tools; `--strict-mcp-config` and `--setting-sources ""`
///   ignore the user's MCP servers, hooks and plugins.
/// - The `system/init` event lists the tools the session actually has. Anything
///   beyond the allowed set stops the process before the model's reply is used.
/// - `--no-session-persistence` and auto-memory off: nothing is written to
///   `~/.claude`, so no transcripts pile up and agent trackers see nothing.
/// History is inlined into the prompt, since each process starts fresh.
enum ClaudeCodeClient {
    static let executablePathKey = "claudeCodeExecutablePath"
    /// Settings › Providers › Claude Code › "Prefer Latest Models". On (the
    /// default): only the family aliases below. Off: every model version the
    /// installed Claude Code offers this account, by full id.
    static let preferLatestModelsKey = "claudeCode.preferLatestModels"
    static var prefersLatestModels: Bool {
        // `bool(forKey:)`, not `as? Bool`: it also reads "NO"/"0" strings (a
        // `-claudeCode.preferLatestModels NO` launch argument arrives as one).
        let defaults = UserDefaults.standard
        return defaults.object(forKey: preferLatestModelsKey) == nil ? true : defaults.bool(forKey: preferLatestModelsKey)
    }
    /// Aliases, not dated ids: Claude Code maps each to the newest model of that
    /// family, so new releases need no HipShot update.
    static let models = ["sonnet", "opus", "fable", "haiku"]
    static let defaultModel = "sonnet"
    static let efforts = ["low", "medium", "high", "xhigh", "max"]
    static let defaultEffort = "medium"

    struct Inspection: Sendable {
        var models: [String]
        var defaultModel: String
        /// Effort levels per model; an empty list means the model takes no `--effort`.
        var efforts: [String: [String]]
        /// "claude.ai · team" style summary of the sign-in, when known.
        var detail: String?
    }

    struct ClientError: LocalizedError, Sendable {
        enum Reason: Sendable { case missing, notSignedIn, protocolFailure }
        let message: String
        var reason: Reason = .protocolFailure
        var errorDescription: String? { message }
    }

    private static let missingMessage = "Claude Code is not installed or HipShot cannot find it. Install Claude Code yourself and sign in by running `claude` once in Terminal. If it is already installed, run `which claude` in Terminal and paste the result into the Claude Code path field in Settings → Providers."
    private static let notSignedInMessage = "Claude Code is not signed in. Run `claude` in Terminal and sign in, then click Check Again."

    // MARK: - Executable lookup

    /// May block for seconds (login-shell probe): call only from a dedicated queue.
    static func executableURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ExecutableLocator.locate(
            "claude",
            explicit: [
                UserDefaults.standard.string(forKey: executablePathKey),
                ProcessInfo.processInfo.environment["HIPSHOT_CLAUDE_PATH"],
            ],
            candidates: ["\(home)/.claude/local/claude"] + ExecutableLocator.commonCandidates("claude")
        )
    }

    // MARK: - Inspect (installed + signed in; the model list is fixed)

    /// `claude auth status` only: no model turn, no usage.
    static func inspect() async throws -> Inspection {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "com.sixthkind.hipshot.claudecode.inspect", qos: .userInitiated).async {
                continuation.resume(with: Result { try inspectBlocking() })
            }
        }
    }

    private static func inspectBlocking() throws -> Inspection {
        guard let executable = executableURL() else {
            throw ClientError(message: missingMessage, reason: .missing)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["auth", "status"]
        process.environment = childEnvironment(executable: executable)
        process.currentDirectoryURL = try? sandboxDirectory()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        do { try process.run() } catch {
            throw ClientError(message: "Couldn't start Claude Code at \(executable.path): \(error.localizedDescription)")
        }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: watchdog)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        guard let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ClientError(message: "Claude Code did not report its sign-in status. Update Claude Code (`claude update`) and try again.")
        }
        guard status["loggedIn"] as? Bool == true else {
            throw ClientError(message: notSignedInMessage, reason: .notSignedIn)
        }
        let detail = [status["authMethod"] as? String, status["subscriptionType"] as? String]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        var inspection = Inspection(
            models: models, defaultModel: defaultModel,
            efforts: Dictionary(uniqueKeysWithValues: models.map { ($0, efforts) }),
            detail: detail.isEmpty ? nil : detail
        )
        if !prefersLatestModels {
            let catalog = try fullCatalogBlocking(executable: executable)
            inspection.models = catalog.models
            inspection.defaultModel = catalog.defaultModel
            inspection.efforts = catalog.efforts
        }
        return inspection
    }

    // MARK: - Full model catalog

    struct Catalog: Equatable, Sendable {
        var models: [String]
        var defaultModel: String
        var efforts: [String: [String]]
    }

    private static let catalogRequestID = "hipshot-models"

    /// Every model version this Claude Code offers the signed-in account, from
    /// the same `initialize` handshake the Agent SDK uses for its model list.
    /// The request goes in and stdin closes: Claude Code answers and exits
    /// without starting a model turn, so this costs no usage.
    private static func fullCatalogBlocking(executable: URL) throws -> Catalog {
        let request: [String: Any] = [
            "type": "control_request",
            "request_id": catalogRequestID,
            "request": ["subtype": "initialize"],
        ]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self) + "\n"
        let child = try ChildProcess(
            executable: executable,
            arguments: [
                "-p",
                "--input-format", "stream-json",
                "--output-format", "stream-json", "--verbose",
                "--tools", "",
                "--strict-mcp-config",
                "--setting-sources", "",
                "--settings", #"{"autoMemoryEnabled":false}"#,
                "--no-session-persistence",
            ],
            directory: try sandboxDirectory(),
            input: line,
            inactivityTimeout: 20
        )
        defer { child.stop() }
        while let event = try child.nextEvent() {
            guard event["type"] as? String == "control_response",
                  let response = event["response"] as? [String: Any],
                  response["request_id"] as? String == catalogRequestID else { continue }
            guard response["subtype"] as? String == "success",
                  let entries = (response["response"] as? [String: Any])?["models"] as? [[String: Any]],
                  let catalog = parseCatalog(entries) else { break }
            return catalog
        }
        throw ClientError(message: "Claude Code did not report its model list. Update Claude Code (`claude update`), or turn Prefer Latest Models back on.\(child.stderrSuffix())")
    }

    /// One row per distinct model id, in Claude Code's own order. Aliases
    /// (`opus`) are listed under the version they resolve to (`claude-opus-5-5`)
    /// so each version appears once; the "default" pseudo-entry is skipped.
    /// Internal so the smoke harness can check it against a fixture.
    static func parseCatalog(_ entries: [[String: Any]]) -> Catalog? {
        var models: [String] = []
        var efforts: [String: [String]] = [:]
        var preferredDefault: String?
        for entry in entries {
            let value = entry["value"] as? String ?? ""
            guard value != "default",
                  let id = (entry["resolvedModel"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
                    ?? (value.isEmpty ? nil : value),
                  efforts[id] == nil else { continue }
            models.append(id)
            efforts[id] = entry["supportsEffort"] as? Bool == true
                ? (entry["supportedEffortLevels"] as? [String] ?? [])
                : []
            if value == defaultModel { preferredDefault = id }
        }
        guard let first = models.first else { return nil }
        return Catalog(models: models, defaultModel: preferredDefault ?? first, efforts: efforts)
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
                label: "com.sixthkind.hipshot.claudecode.turn.\(UUID().uuidString)",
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

    /// The command line for one turn. Internal so the smoke harness can print it.
    static func arguments(model: String, effort: String?, webSearch: Bool, systemPrompt: String) -> [String] {
        var arguments = [
            "-p",
            "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--input-format", "text",
            "--model", model,
            "--tools", webSearch ? "WebSearch" : "",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--settings", #"{"autoMemoryEnabled":false}"#,
            "--no-session-persistence",
            // "Don't ask" denies anything not explicitly allowed instead of
            // prompting (there is no one to answer a prompt here).
            "--permission-mode", "dontAsk",
            "--system-prompt", systemPrompt,
        ]
        if webSearch { arguments += ["--allowedTools", "WebSearch"] }
        if let effort, efforts.contains(effort) { arguments += ["--effort", effort] }
        return arguments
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
            continuation.yield(.status("Starting Claude Code…"))
            guard let executable = executableOverride ?? executableURL() else {
                throw ClientError(message: missingMessage, reason: .missing)
            }
            try holder.checkCancellation()
            let model = config.model.isEmpty ? defaultModel : config.model
            let child = try ChildProcess(
                executable: executable,
                arguments: arguments(
                    model: model, effort: config.reasoningEffort, webSearch: webSearch,
                    systemPrompt: systemPrompt(from: history, webSearch: webSearch)
                ),
                directory: try sandboxDirectory(),
                input: transcript(from: history),
                inactivityTimeout: inactivityTimeout
            )
            holder.set(child)
            defer { child.stop() }

            let allowedTools: Set<String> = webSearch ? ["WebSearch"] : []
            var verified = false
            var answer = ""
            var thoughts = ""
            var searchedCalls = Set<String>()
            while let event = try child.nextEvent() {
                try holder.checkCancellation()
                switch event["type"] as? String {
                case "system" where event["subtype"] as? String == "init":
                    // Safety gate: the session must have exactly the tools
                    // HipShot asked for, and no MCP servers.
                    let tools = Set((event["tools"] as? [String]) ?? [])
                    let servers = (event["mcp_servers"] as? [Any]) ?? []
                    guard tools.isSubset(of: allowedTools), servers.isEmpty else {
                        child.stop()
                        throw ClientError(message: "Claude Code started with tools HipShot did not allow (\(tools.sorted().joined(separator: ", "))), so the request was stopped. Update Claude Code and try again.")
                    }
                    verified = true
                    continuation.yield(.status("Waiting for \(model)…"))

                case "stream_event":
                    guard verified, let inner = event["event"] as? [String: Any] else { continue }
                    if inner["type"] as? String == "content_block_start",
                       (inner["content_block"] as? [String: Any])?["type"] as? String == "text",
                       !answer.isEmpty, !answer.hasSuffix("\n") {
                        // A second text block (after a search) starts a new paragraph.
                        answer += "\n\n"
                    }
                    guard inner["type"] as? String == "content_block_delta",
                          let delta = inner["delta"] as? [String: Any] else { continue }
                    if delta["type"] as? String == "text_delta", let text = delta["text"] as? String {
                        answer += text
                        continuation.yield(.partial(answer))
                    } else if delta["type"] as? String == "thinking_delta",
                              let text = delta["thinking"] as? String, !text.isEmpty {
                        thoughts += text
                        continuation.yield(.reasoning(thoughts))
                    }

                case "assistant":
                    // Whole messages repeat the streamed text; only the search
                    // calls (with their final query) are read from them.
                    guard verified else { continue }
                    let content = ((event["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                    for block in content where block["type"] as? String == "tool_use" && block["name"] as? String == "WebSearch" {
                        guard let id = block["id"] as? String, !searchedCalls.contains(id),
                              let query = (block["input"] as? [String: Any])?["query"] as? String else { continue }
                        searchedCalls.insert(id)
                        continuation.yield(.activity("Claude searched the web: \(query.trimmingCharacters(in: .whitespacesAndNewlines))"))
                    }

                case "result":
                    guard verified else {
                        throw ClientError(message: "Claude Code ended before starting a session.\(child.stderrSuffix())")
                    }
                    let resultText = (event["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if event["is_error"] as? Bool == true {
                        continuation.yield(.error(resultText.isEmpty ? "Claude Code reported an error." : "Claude Code: \(resultText)"))
                    } else if !answer.isEmpty {
                        continuation.yield(.done(answer))
                    } else if !resultText.isEmpty {
                        continuation.yield(.done(resultText))
                    } else {
                        continuation.yield(.error("Claude Code ended the turn without a reply."))
                    }
                    return

                default:
                    continue
                }
            }
            if child.timedOut {
                continuation.yield(.error("Claude Code stopped responding for \(Int(inactivityTimeout)) seconds and was stopped."))
            } else if !holder.isStopped {
                continuation.yield(.error("Claude Code exited before the response completed. Update Claude Code and try again.\(child.stderrSuffix())"))
            }
        } catch is CancellationError {
            return
        } catch let error as ClientError {
            if !holder.isStopped { continuation.yield(.error(error.message)) }
        } catch {
            if !holder.isStopped { continuation.yield(.error("Claude Code failed: \(error.localizedDescription)")) }
        }
    }

    // MARK: - Prompt

    /// Replaces Claude Code's own (coding-agent) system prompt entirely.
    private static func systemPrompt(from history: [OpenAIChatClient.WireMessage], webSearch: Bool) -> String {
        let base = webSearch
            ? "You are a plain chat assistant inside HipShot, a macOS menu bar app. Your only tool is web search: use it when the question needs current or external information. You cannot read files, run commands or open pages; do not claim to."
            : "You are a plain chat assistant inside HipShot, a macOS menu bar app. You have no tools: do not claim to read files, run commands or browse. Answer from the conversation."
        let user = history.first { $0.role == "system" }.map(text)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return user.isEmpty ? base : "\(base)\n\n\(user)"
    }

    /// The earlier turns and the new message as one prompt, since a fresh
    /// process has no memory of the conversation.
    private static func transcript(from history: [OpenAIChatClient.WireMessage]) -> String {
        let turns = history.filter { $0.role == "user" || $0.role == "assistant" }
        guard let last = turns.last else { return "" }
        let prior = turns.dropLast().map { "\($0.role == "user" ? "User" : "Assistant"): \(text($0))" }
        guard !prior.isEmpty else { return text(last) }
        return "Conversation so far:\n" + prior.joined(separator: "\n\n")
            + "\n\nCurrent message from the user (reply to this):\n\(text(last))"
    }

    private static func text(_ message: OpenAIChatClient.WireMessage) -> String {
        switch message.content {
        case .text(let value): return value
        case .parts(let parts): return parts.compactMap(\.text).joined(separator: "\n")
        case nil: return ""
        }
    }

    // MARK: - Process plumbing

    /// Empty scratch directory used as the working directory, so even a
    /// misbehaving session has nothing of the user's in reach.
    private static func sandboxDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = support.appending(path: "\(AppPaths.supportFolderName)/claude-code-sandbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Credential variables Claude Code would otherwise prefer over its own
    /// stored login. HipShot never supplies or forwards a credential: dropping
    /// these means Claude Code always signs in exactly as the user set it up
    /// in Terminal, and a key that merely happens to be in HipShot's launch
    /// environment can't silently switch the provider to API billing.
    static let strippedEnvironmentKeys: Set<String> = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
    ]

    private static func childEnvironment(executable: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in strippedEnvironmentKeys { environment[key] = nil }
        let directory = executable.deletingLastPathComponent().path
        environment["PATH"] = [directory, "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin"]
            .joined(separator: ":")
        return environment
    }

    /// Lets the cancel path (Stop button, stream teardown) reach the live child.
    private final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var child: ChildProcess?
        private var stopped = false

        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

        func set(_ child: ChildProcess) {
            lock.lock()
            if stopped { lock.unlock(); child.stop() } else { self.child = child; lock.unlock() }
        }
        func stop() {
            lock.lock()
            let active = child
            child = nil
            stopped = true
            lock.unlock()
            active?.stop()
        }
        func checkCancellation() throws {
            if isStopped { throw CancellationError() }
        }
    }

    /// One `claude -p` child printing newline-delimited JSON events. Blocking
    /// by design: always used from a dedicated dispatch queue.
    private final class ChildProcess: @unchecked Sendable {
        private let process = Process()
        private let output = Pipe()
        private let errorOutput = Pipe()
        private let lock = NSLock()
        private var stopped = false
        private var didTimeOut = false
        private var lastActivity = DispatchTime.now().uptimeNanoseconds
        private var readBuffer = Data()
        private var stderrTail = Data()
        private var timer: DispatchSourceTimer?

        var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return didTimeOut }

        /// A write to a terminated child must throw, not SIGPIPE the whole app.
        private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

        init(executable: URL, arguments: [String], directory: URL, input: String, inactivityTimeout: TimeInterval) throws {
            _ = ChildProcess.ignoreSIGPIPE
            let inputPipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardInput = inputPipe
            process.standardOutput = output
            process.standardError = errorOutput
            process.environment = ClaudeCodeClient.childEnvironment(executable: executable)
            do { try process.run() } catch {
                throw ClientError(message: "Couldn't start Claude Code at \(executable.path): \(error.localizedDescription)")
            }
            errorOutput.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; return }
                self?.appendStderr(data)
            }
            startWatchdog(inactivityTimeout)
            // The prompt goes in whole, then EOF tells Claude Code it is complete.
            // Written off this queue so a large prompt can't deadlock against a
            // child that is already writing output we haven't read yet.
            let writer = inputPipe.fileHandleForWriting
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: Data(input.utf8))
                try? writer.close()
            }
        }

        private func startWatchdog(_ timeout: TimeInterval) {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.sixthkind.hipshot.claudecode.watchdog"))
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

        func nextEvent() throws -> [String: Any]? {
            while true {
                if let newline = readBuffer.firstIndex(of: 0x0A) {
                    let line = readBuffer[..<newline]
                    readBuffer.removeSubrange(...newline)
                    guard !line.isEmpty,
                          let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
                    else { continue }
                    lock.lock(); lastActivity = DispatchTime.now().uptimeNanoseconds; lock.unlock()
                    return object
                }
                // availableData returns as soon as ANY bytes arrive.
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

        func stderrSuffix() -> String {
            lock.lock(); defer { lock.unlock() }
            let text = String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "" : " Claude Code said: \(text)"
        }
    }
}

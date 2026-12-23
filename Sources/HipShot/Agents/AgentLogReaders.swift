import Foundation

/// What a log line says, as far as the monitor cares.
enum AgentLogEvent {
    case usage(AgentUsageRecord)
    /// A prompt was sent: a turn starts (or restarts) at this time.
    case turnBegan(Date)
    /// The reply is finished (or was interrupted).
    case turnEnded(Date)
    case limits(AgentLimits)
}

/// Where reading of one log file has got to. Codable: the monitor keeps these
/// between launches so a relaunch reads only what was appended since.
struct AgentFileState: Codable {
    var kind: AgentKind
    var offset: UInt64 = 0
    var inode: UInt64 = 0
    var modified: Date = .distantPast
    var session = ""
    var project = ""
    var model = ""
    /// The open turn's start, nil between turns.
    var turnStart: Date?
    /// Time of the newest line read.
    var lastActivity: Date?
    /// Codex: the file has per-response records, so `token_count` events only
    /// carry rate limits.
    var codexHasRecords = false
    var codexLastTotal = 0

    init(kind: AgentKind) { self.kind = kind }
}

private extension Data {
    func contains(_ needle: Data) -> Bool { range(of: needle) != nil }
}

private func bytes(_ s: String) -> Data { Data(s.utf8) }

private func lastPathComponent(_ path: String?) -> String {
    guard let path, !path.isEmpty else { return "" }
    var p = path
    // Claude Code worktrees live under <repo>/.claude/worktrees/<name>.
    if let r = p.range(of: "/.claude/worktrees/") { p = String(p[..<r.lowerBound]) }
    return (p as NSString).lastPathComponent
}

private func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

// MARK: - Claude Code

/// `~/.claude/projects/<folder>/<session>.jsonl`, one JSON object per line.
enum ClaudeLogReader {
    private static let assistantTag = bytes(#""type":"assistant""#)
    private static let userTag = bytes(#""type":"user""#)
    private static let endReasons: Set<String> = ["end_turn", "stop_sequence", "max_tokens", "refusal"]

    static func read(line: Data, state: inout AgentFileState) -> [AgentLogEvent] {
        let isAssistant = line.contains(assistantTag)
        let isUser = !isAssistant && line.contains(userTag)
        guard isAssistant || isUser,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return [] }
        guard let date = (object["timestamp"] as? String).flatMap(AgentTimestamp.parse) else { return [] }
        if let s = object["sessionId"] as? String, state.session.isEmpty { state.session = s }
        if let cwd = object["cwd"] as? String { state.project = lastPathComponent(cwd) }
        // Subagent (sidechain) lines belong to the parent's turn: they keep
        // it active but never start or end it.
        let sidechain = object["isSidechain"] as? Bool == true
        state.lastActivity = max(state.lastActivity ?? date, date)

        guard let message = object["message"] as? [String: Any] else { return [] }
        if isUser {
            guard !sidechain, object["isMeta"] as? Bool != true else { return [] }
            // The summary /compact writes is not a prompt: nothing replies to it.
            if object["isCompactSummary"] as? Bool == true
                || object["isVisibleInTranscriptOnly"] as? Bool == true { return [] }
            let text = userText(message["content"])
            guard let text else { return [] } // only tool results: mid-turn
            if text.hasPrefix("[Request interrupted by user") { return [.turnEnded(date)] }
            // `!` shell commands run without the model.
            if text.hasPrefix("<bash-") { return [] }
            if text.hasPrefix("<command-name>") || text.hasPrefix("<local-command") {
                // Slash commands. /clear ends whatever was running.
                return text.contains("<command-name>/clear") ? [.turnEnded(date)] : []
            }
            return [.turnBegan(date)]
        }

        var events: [AgentLogEvent] = []
        let model = message["model"] as? String ?? ""
        if let usage = message["usage"] as? [String: Any], !model.hasPrefix("<") {
            if !model.isEmpty { state.model = model }
            var tokens = AgentTokens()
            tokens.input = int(usage["input_tokens"])
            tokens.cacheWrite = int(usage["cache_creation_input_tokens"])
            tokens.cacheRead = int(usage["cache_read_input_tokens"])
            tokens.output = int(usage["output_tokens"])
            if let creation = usage["cache_creation"] as? [String: Any] {
                tokens.cacheWriteLong = min(tokens.cacheWrite, int(creation["ephemeral_1h_input_tokens"]))
            }
            let id = message["id"] as? String ?? UUID().uuidString
            let request = object["requestId"] as? String ?? ""
            events.append(.usage(AgentUsageRecord(
                key: "claude:\(id):\(request)", kind: .claude, date: date, model: model,
                project: state.project, session: state.session, tokens: tokens,
                cost: AgentPricing.cost(tokens, model: model)
            )))
        }
        if !sidechain, let reason = message["stop_reason"] as? String, endReasons.contains(reason) {
            events.append(.turnEnded(date))
        } else if !sidechain, state.turnStart == nil {
            // Opened mid-turn (or the prompt line was before the read window).
            events.append(.turnBegan(date))
        }
        return events
    }

    /// The prompt text of a user message; nil when it carries only tool results.
    private static func userText(_ content: Any?) -> String? {
        if let s = content as? String { return s }
        guard let blocks = content as? [[String: Any]] else { return nil }
        for block in blocks where block["type"] as? String == "text" {
            return block["text"] as? String ?? ""
        }
        return blocks.contains { $0["type"] as? String == "image" } ? "" : nil
    }
}

// MARK: - Codex

/// `~/.codex/sessions/YYYY/MM/DD/rollout-….jsonl`.
enum CodexLogReader {
    private static let tags = [
        "session_meta", "turn_context", "token_usage_record",
        "task_started", "task_complete", "turn_aborted", "token_count",
    ].map { bytes(#""type":""# + $0 + "\"") }

    private static let timestampTag = bytes(#""timestamp":""#)

    static func read(line: Data, state: inout AgentFileState) -> [AgentLogEvent] {
        // Every line (tool calls, streamed items) shows the turn is still
        // moving, not only the tagged ones read below.
        if let range = line.range(of: timestampTag) {
            let rest = line[range.upperBound...]
            if let end = rest.firstIndex(of: UInt8(ascii: "\"")),
               let stamp = String(data: rest[..<end], encoding: .utf8),
               let date = AgentTimestamp.parse(stamp) {
                state.lastActivity = max(state.lastActivity ?? date, date)
            }
        }
        guard tags.contains(where: { line.contains($0) }),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String,
              let payload = object["payload"] as? [String: Any] else { return [] }
        let date = (object["timestamp"] as? String).flatMap(AgentTimestamp.parse) ?? Date()
        state.lastActivity = max(state.lastActivity ?? date, date)

        switch type {
        case "session_meta":
            state.session = payload["id"] as? String ?? payload["session_id"] as? String ?? state.session
            if let cwd = payload["cwd"] as? String { state.project = lastPathComponent(cwd) }
            return []
        case "turn_context":
            if let model = payload["model"] as? String, !model.isEmpty { state.model = model }
            if let cwd = payload["cwd"] as? String { state.project = lastPathComponent(cwd) }
            return []
        case "token_usage_record":
            state.codexHasRecords = true
            guard let usage = payload["usage"] as? [String: Any] else { return [] }
            let id = payload["response_id"] as? String ?? UUID().uuidString
            return [.usage(record(usage, key: "codex:\(id)", date: date, state: state))]
        case "event_msg":
            break
        default:
            return []
        }

        switch payload["type"] as? String {
        case "task_started":
            let started = AgentTimestamp.parse(any: payload["started_at"]) ?? date
            return [.turnBegan(started)]
        case "task_complete", "turn_aborted":
            return [.turnEnded(date)]
        case "token_count":
            var events: [AgentLogEvent] = []
            if let limits = rateLimits(payload["rate_limits"], observed: date) { events.append(.limits(limits)) }
            // Older logs: no per-response records, only running totals.
            if !state.codexHasRecords, let info = payload["info"] as? [String: Any],
               let last = info["last_token_usage"] as? [String: Any] {
                let total = int((info["total_token_usage"] as? [String: Any])?["total_tokens"])
                if total != state.codexLastTotal {
                    state.codexLastTotal = total
                    events.append(.usage(record(last, key: "codex:\(state.session):total:\(total)", date: date, state: state)))
                }
            }
            return events
        default:
            return []
        }
    }

    private static func record(_ usage: [String: Any], key: String, date: Date, state: AgentFileState) -> AgentUsageRecord {
        let cached = int(usage["cached_input_tokens"])
        let written = int(usage["cache_write_input_tokens"])
        var tokens = AgentTokens()
        // `input_tokens` includes the cache; `output_tokens` includes reasoning.
        tokens.input = max(0, int(usage["input_tokens"]) - cached - written)
        tokens.cacheRead = cached
        tokens.cacheWrite = written
        tokens.output = int(usage["output_tokens"])
        return AgentUsageRecord(
            key: key, kind: .codex, date: date, model: state.model, project: state.project,
            session: state.session, tokens: tokens, cost: AgentPricing.cost(tokens, model: state.model)
        )
    }

    /// `rate_limits.primary` / `.secondary` of the main ("codex") bucket.
    static func rateLimits(_ value: Any?, observed: Date) -> AgentLimits? {
        guard let limits = value as? [String: Any] else { return nil }
        if let id = limits["limit_id"] as? String, !id.isEmpty, id != "codex" { return nil }
        var windows: [AgentLimitWindow] = []
        for slot in ["primary", "secondary"] {
            guard let w = limits[slot] as? [String: Any],
                  let used = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
            let minutes = int(w["window_minutes"])
            var resets = AgentTimestamp.parse(any: w["resets_at"])
            if resets == nil, let inSeconds = (w["resets_in_seconds"] as? NSNumber)?.doubleValue {
                resets = observed.addingTimeInterval(inSeconds)
            }
            windows.append(AgentLimitWindow(
                id: "codex.\(slot)", span: AgentLimitWindow.span(forMinutes: minutes), minutes: minutes,
                usedPercent: min(100, max(0, used)), resetsAt: resets
            ))
        }
        guard !windows.isEmpty else { return nil }
        let plan = (limits["plan_type"] as? String).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return AgentLimits(windows: windows, plan: plan, observed: observed)
    }
}

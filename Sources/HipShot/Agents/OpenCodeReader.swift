import Foundation
import SQLite3

/// OpenCode keeps its sessions in `~/.local/share/opencode/opencode.db`
/// (SQLite). Older versions write `message` (+ `session`), newer ones
/// `session_message` (+ `session_v2`); both are read when present. Opened
/// read-only; the database is re-queried whenever it (or its WAL) changes.
enum OpenCodeReader {
    /// How long an unanswered prompt or unfinished reply counts as working.
    static let openQuiet: TimeInterval = 120
    struct Result {
        var records: [AgentUsageRecord] = []
        var live: [AgentLiveTurn] = []
        var lastActivity: Date?
    }

    /// Sessions HipShot itself opened (its OpenCode chat provider): never
    /// reported as an agent at work.
    private static let ownLock = NSLock()
    nonisolated(unsafe) private static var ownSessions: Set<String> = []

    static func markOwnSession(_ id: String) {
        ownLock.lock(); ownSessions.insert(id); ownLock.unlock()
    }

    private static func isOwn(_ id: String) -> Bool {
        ownLock.lock(); defer { ownLock.unlock() }
        return ownSessions.contains(id)
    }

    private struct Row {
        var id: String
        var session: String
        var type: String // user / assistant / idle
        var created: Date
        var updated: Date
        var data: [String: Any]
        var directory: String
    }

    static func read(database path: String, since: Date, now: Date = Date()) -> Result {
        var db: OpaquePointer?
        let uri = "file:\(path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return Result()
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        let tables = Set(strings(db, "SELECT name FROM sqlite_master WHERE type='table'"))
        let ms = Int64(since.timeIntervalSince1970 * 1000)
        var rows: [Row] = []
        if tables.contains("message") {
            let join = tables.contains("session") ? "LEFT JOIN session s ON s.id = m.session_id" : ""
            let dir = tables.contains("session") ? "s.directory" : "''"
            rows += query(db, """
                SELECT m.id, m.session_id, '', m.time_created, m.time_updated, m.data, \(dir)
                FROM message m \(join) WHERE m.time_created >= ? ORDER BY m.session_id, m.time_created
                """, since: ms)
        }
        if tables.contains("session_message") {
            let join = tables.contains("session_v2") ? "LEFT JOIN session_v2 s ON s.id = m.session_id" : ""
            let dir = tables.contains("session_v2") ? "s.directory" : "''"
            rows += query(db, """
                SELECT m.id, m.session_id, m.type, m.time_created, m.time_updated, m.data, \(dir)
                FROM session_message m \(join)
                WHERE m.time_created >= ? AND m.type IN ('user', 'assistant', 'idle')
                ORDER BY m.session_id, m.seq
                """, since: ms)
        }

        var result = Result()
        var bySession: [String: [Row]] = [:]
        for row in rows where !isOwn(row.session) {
            bySession[row.session, default: []].append(row)
            result.lastActivity = max(result.lastActivity ?? row.updated, row.updated)
        }
        for (session, list) in bySession {
            var turnStart: Date?
            var turnTokens = AgentTokens()
            var turnCost: Double? = 0
            var model = ""
            var project = ""
            for row in list {
                let role = row.type.isEmpty ? (row.data["role"] as? String ?? "") : row.type
                let cwd = (row.data["path"] as? [String: Any])?["cwd"] as? String ?? row.directory
                if !cwd.isEmpty { project = (cwd as NSString).lastPathComponent }
                switch role {
                case "user":
                    turnStart = row.created
                    turnTokens = AgentTokens()
                    turnCost = 0
                case "assistant":
                    let rowModel = row.data["modelID"] as? String
                        ?? (row.data["model"] as? [String: Any])?["id"] as? String
                        ?? (row.data["model"] as? String) ?? ""
                    if !rowModel.isEmpty { model = rowModel }
                    guard let t = row.data["tokens"] as? [String: Any] else { continue }
                    let tokens = Self.tokens(t)
                    guard tokens.total > 0 || tokens.reasoning > 0 else { continue }
                    let own = (row.data["cost"] as? NSNumber)?.doubleValue
                    let cost = AgentPricing.cost(tokens, model: model) ?? (own.flatMap { $0 > 0 ? $0 : nil })
                    result.records.append(AgentUsageRecord(
                        key: "opencode:\(row.id)", kind: .opencode, date: row.created, model: model,
                        project: project, session: session, tokens: tokens, cost: cost
                    ))
                    turnTokens = turnTokens + tokens
                    if let c = cost, let sum = turnCost { turnCost = sum + c } else { turnCost = nil }
                default:
                    break
                }
            }
            // Is the newest turn still being worked on?
            guard let last = list.last, let start = turnStart else { continue }
            let age = now.timeIntervalSince(last.updated)
            let role = last.type.isEmpty ? (last.data["role"] as? String ?? "") : last.type
            let finish = last.data["finish"] as? String
            let completed = ((last.data["time"] as? [String: Any])?["completed"]) != nil
            let working: Bool
            switch role {
            // A prompt with no reply yet, or a reply that stopped without
            // finishing (aborted): only while recent, so an aborted turn
            // does not linger.
            case "user": working = age < OpenCodeReader.openQuiet
            case "assistant":
                if last.data["error"] != nil { working = false }
                // Still streaming, or finished without saying why and quiet
                // for under 30s (another step may follow).
                else if finish == nil || finish == "unknown" { working = completed ? age < 30 : age < OpenCodeReader.openQuiet }
                else if finish == "tool-calls" { working = age < 120 }
                else { working = false }
            default: working = false
            }
            if working, AgentProcesses.openCodeRunning {
                result.live.append(AgentLiveTurn(
                    id: "opencode:\(session)", kind: .opencode, started: start, lastActivity: last.updated,
                    model: model, project: project, tokens: turnTokens, cost: turnCost
                ))
            }
        }
        return result
    }

    /// `tokens` of an assistant row: input excludes the cache, output excludes reasoning.
    private static func tokens(_ t: [String: Any]) -> AgentTokens {
        func n(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }
        let cache = t["cache"] as? [String: Any]
        var tokens = AgentTokens()
        tokens.input = n(t["input"])
        tokens.cacheWrite = n(cache?["write"])
        tokens.cacheRead = n(cache?["read"])
        tokens.output = n(t["output"])
        tokens.reasoning = n(t["reasoning"])
        return tokens
    }

    // MARK: - SQLite helpers

    private static func strings(_ db: OpaquePointer, _ sql: String) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    private static func query(_ db: OpaquePointer, _ sql: String, since: Int64) -> [Row] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, since)
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        func date(_ i: Int32) -> Date {
            Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, i)) / 1000)
        }
        var rows: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let json = text(5)
            let data = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            rows.append(Row(
                id: text(0), session: text(1), type: text(2), created: date(3), updated: date(4),
                data: data, directory: text(6)
            ))
        }
        return rows
    }
}

import AppKit
import Combine
import CoreServices
import Foundation

/// Watches the local logs of Claude Code, Codex and OpenCode and publishes
/// usage, spend, plan limits and the turns being worked on right now.
///
/// Everything is read from disk (plus Claude's limits from its own CLI);
/// nothing is sent anywhere. Reading happens on one serial queue: FSEvents
/// reports changed files, a 2s poll re-reads files that are being written
/// (FSEvents may only report an append when the file closes), and a 60s
/// sweep picks up anything missed. Per-file read positions and the records
/// read so far are kept on disk, so a relaunch reads only what is new.
@MainActor
final class AgentMonitor: ObservableObject {
    static let shared = AgentMonitor()

    /// A turn with no writes for this long is not shown as working.
    nonisolated static let idleTurn: TimeInterval = 600
    /// How far back usage is kept (the longest period is 30 days).
    nonisolated static let horizon: TimeInterval = 31 * 86400

    nonisolated static let enabledKey = "agentMonitorEnabled"
    nonisolated static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    @Published private(set) var snapshot = AgentSnapshot()
    /// The Agents page is on screen: plan limits refresh more often.
    var pageVisible = false {
        didSet { if pageVisible != oldValue { engine.refreshClaudeLimits(visible: pageVisible) } }
    }

    private let engine = AgentEngine()
    private(set) var isRunning = false
    private var defaultsObserver: AnyCancellable?

    private init() {
        engine.onSnapshot = { [weak self] snapshot in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, self.snapshot != snapshot else { return }
                    self.snapshot = snapshot
                }
            }
        }
    }

    /// Starts or stops with Settings › Monitor › Monitor coding agents, and
    /// re-reads when a harness is switched on or off.
    func startFollowingSettings() {
        apply()
        defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
    }

    private var appliedKinds: Set<AgentKind> = []

    private func apply() {
        let kinds = Set(AgentKind.allCases.filter(\.isEnabled))
        if Self.isEnabled {
            if !isRunning || kinds != appliedKinds {
                appliedKinds = kinds
                isRunning = true
                engine.start(kinds: kinds)
            }
        } else if isRunning {
            isRunning = false
            engine.stop()
            snapshot = AgentSnapshot()
        }
    }

    /// Smoke harness: runs on these harnesses without following Settings.
    func smokeStart(kinds: Set<AgentKind>) {
        isRunning = true
        engine.start(kinds: kinds)
    }

    /// Writes the read positions now (at quit).
    func saveNow() { engine.saveNow() }

    /// The folders being read, for Settings.
    nonisolated static func watchedLocations() -> [(AgentKind, String)] {
        AgentEngine.roots(for: Set(AgentKind.allCases)).map { ($0.kind, $0.url.path) }
    }

    /// `--smoke-agents`: one full read, synchronously, then the snapshot.
    nonisolated static func smokeSnapshot() -> AgentSnapshot {
        let engine = AgentEngine()
        return engine.readOnce(kinds: Set(AgentKind.allCases))
    }
}

// MARK: - Processes

/// Which agent CLIs are running, from the process table. Used to close turns
/// whose process went away without writing an end (Ctrl-C, closed terminal).
enum AgentProcesses {
    /// Smoke harness: pretend these are the running executables' paths.
    nonisolated(unsafe) static var override: [String]?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (at: Date, paths: [String]) = (.distantPast, [])

    /// Executable paths of every process we can see, cached for 10s.
    static func paths() -> [String] {
        if let override { return override }
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(cached.at) < 10 { return cached.paths }
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var result: [String] = []
        var buffer = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
                result.append(String(cString: buffer))
            }
        }
        cached = (Date(), result)
        return result
    }

    /// A Codex CLI session. The app-server daemon is always up, and HipShot
    /// starts its own for limits, so neither counts.
    static var codexRunning: Bool {
        paths().contains { ($0 as NSString).lastPathComponent == "codex" && !$0.contains("app-server") }
    }

    static var codexDaemonRunning: Bool {
        paths().contains { ($0 as NSString).lastPathComponent == "codex" && $0.contains("app-server") }
    }

    static var openCodeRunning: Bool {
        paths().contains { ($0 as NSString).lastPathComponent == "opencode" }
    }
}

// MARK: - Engine

/// All state lives on `queue`.
final class AgentEngine: @unchecked Sendable {
    struct Root {
        var kind: AgentKind
        var url: URL
        /// OpenCode: the database file, not a folder.
        var isDatabase = false
    }

    private let queue = DispatchQueue(label: "hipshot.agents", qos: .utility)
    var onSnapshot: ((AgentSnapshot) -> Void)?

    private var kinds: Set<AgentKind> = []
    private var roots: [Root] = []
    private var files: [String: AgentFileState] = [:]
    private var records: [String: AgentUsageRecord] = [:]
    private var limits: [AgentKind: AgentLimits] = [:]
    private var openCode = OpenCodeReader.Result()
    private var openCodeStamp: Date = .distantPast
    private var claudeSessions: [String: ClaudeSession] = [:]
    private var watcher: AgentFSWatcher?
    private var pollTimer: DispatchSourceTimer?
    private var running = false
    private var generation = 0
    private var dirty = false
    private var lastSave = Date()
    private var lastSweep = Date.distantPast
    private var snapshotScheduled = false
    private var lastLiveIDs: [String] = []
    private var loaded = false
    // Claude limits
    /// Live plan-limit reads (Claude CLI, Codex app-server), per harness.
    private var limitsInFlight: Set<AgentKind> = []
    private var nextLimitsCheck: [AgentKind: Date] = [:]
    private var limitsFailures: [AgentKind: Int] = [:]
    private var pageVisible = false

    private struct ClaudeSession {
        var pid: Int32
        var busy: Bool
        var updated: Date
    }

    // MARK: Lifecycle

    func start(kinds: Set<AgentKind>) {
        queue.async { [self] in
            stopLocked()
            running = true
            generation += 1
            self.kinds = kinds
            roots = Self.roots(for: kinds)
            if !loaded { loadCache(); loaded = true }
            // Drop what a disabled harness left behind.
            records = records.filter { kinds.contains($0.value.kind) }
            files = files.filter { kinds.contains($0.value.kind) }
            sweep()
            makeWatcher()
            startPolling()
            refreshLimitsLocked(force: true)
            buildSnapshot()
        }
    }

    func stop() {
        queue.async { [self] in
            stopLocked()
            save()
        }
    }

    private func stopLocked() {
        running = false
        watcher = nil
        pollTimer?.cancel()
        pollTimer = nil
    }

    func saveNow() {
        queue.sync { save() }
    }

    /// One synchronous read for the smoke test: no cache, no watcher.
    func readOnce(kinds: Set<AgentKind>) -> AgentSnapshot {
        queue.sync {
            self.kinds = kinds
            roots = Self.roots(for: kinds)
            sweep()
            refreshClaudeSessions()
            closeEndedTurns(now: Date())
            if kinds.contains(.claude), case .limits(let l) = ClaudeLimitsFetcher.fetch() { limits[.claude] = l }
            if kinds.contains(.codex), case .limits(let l) = CodexLimitsFetcher.fetch() { limits[.codex] = l }
            return makeSnapshot()
        }
    }

    // MARK: Roots

    /// Smoke harness: same format as HIPSHOT_AGENT_ROOTS.
    nonisolated(unsafe) static var rootsOverride: String?

    /// The folders (and OpenCode database) to read. `HIPSHOT_AGENT_ROOTS`
    /// overrides them for testing: "claude=/a,codex=/b,opencode=/c/opencode.db".
    static func roots(for kinds: Set<AgentKind>) -> [Root] {
        var all: [Root] = []
        if let override = rootsOverride ?? ProcessInfo.processInfo.environment["HIPSHOT_AGENT_ROOTS"], !override.isEmpty {
            for part in override.split(separator: ",") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2, let kind = AgentKind(rawValue: pair[0]) else { continue }
                all.append(Root(kind: kind, url: URL(fileURLWithPath: pair[1]), isDatabase: kind == .opencode))
            }
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let env = ProcessInfo.processInfo.environment
            var claudeDirs = [home.appending(path: ".claude/projects"), home.appending(path: ".config/claude/projects")]
            if let custom = env["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
                claudeDirs.insert(URL(fileURLWithPath: custom).appending(path: "projects"), at: 0)
            }
            let codexHome = env["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appending(path: ".codex")
            all += claudeDirs.map { Root(kind: .claude, url: $0) }
            all += [Root(kind: .codex, url: codexHome.appending(path: "sessions")),
                    Root(kind: .codex, url: codexHome.appending(path: "archived_sessions"))]
            all.append(Root(kind: .opencode, url: home.appending(path: ".local/share/opencode/opencode.db"), isDatabase: true))
        }
        var seen = Set<String>()
        return all.filter { kinds.contains($0.kind) && seen.insert($0.url.resolvingSymlinksInPath().path).inserted }
    }

    // MARK: Reading

    /// Reads every log modified within the horizon (only what is new in each).
    private func sweep() {
        lastSweep = Date()
        let cutoff = Date().addingTimeInterval(-AgentMonitor.horizon)
        let fm = FileManager.default
        for root in roots {
            if root.isDatabase {
                refreshOpenCode(force: true)
                continue
            }
            guard let enumerator = fm.enumerator(
                at: root.url, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let modified, modified > cutoff else { continue }
                if let known = files[url.path], known.modified == modified { continue }
                readFile(url.path, kind: root.kind)
            }
        }
        prune()
    }

    /// FSEvents reports real paths (/private/var/…, symlinks followed); the
    /// roots may be spelled through a symlink. URL.resolvingSymlinksInPath
    /// strips "/private", so realpath(3) it is.
    private func kind(forPath path: String) -> AgentKind? {
        roots.first { !$0.isDatabase && path.hasPrefix($0.url.path) }?.kind
            ?? roots.first { !$0.isDatabase && path.hasPrefix(Self.realPath($0.url.path)) }?.kind
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Reads what was appended to `path` since the last read.
    private func readFile(_ path: String, kind: AgentKind) {
        var info = stat()
        guard stat(path, &info) == 0 else {
            files[path] = nil
            return
        }
        let size = UInt64(info.st_size)
        let inode = UInt64(info.st_ino)
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                            + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        var state = files[path] ?? AgentFileState(kind: kind)
        if state.inode != inode || size < state.offset {
            state = AgentFileState(kind: kind)
            state.inode = inode
        }
        if kind == .claude, state.session.isEmpty {
            state.session = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        state.modified = modified
        guard size > state.offset, let handle = FileHandle(forReadingAtPath: path) else {
            files[path] = state
            return
        }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: state.offset) } catch { return }

        // In chunks, so a first read of a large log stays small in memory.
        var pending = Data()
        let chunkSize = 4 << 20
        while true {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            pending.append(chunk)
            var start = pending.startIndex
            while let nl = pending[start...].firstIndex(of: 0x0A) {
                let line = pending[start..<nl]
                if !line.isEmpty { apply(line: Data(line), state: &state, path: path) }
                start = pending.index(after: nl)
            }
            state.offset += UInt64(start - pending.startIndex)
            pending = Data(pending[start...])
        }
        // A trailing line without its newline is still being written: left
        // for the next read.
        files[path] = state
        dirty = true
    }

    private func apply(line: Data, state: inout AgentFileState, path: String) {
        let events: [AgentLogEvent]
        switch state.kind {
        case .claude: events = ClaudeLogReader.read(line: line, state: &state)
        case .codex: events = CodexLogReader.read(line: line, state: &state)
        case .opencode: events = []
        }
        for event in events {
            switch event {
            case .usage(let record):
                if let existing = records[record.key] {
                    var merged = existing
                    merged.tokens = existing.tokens.merged(with: record.tokens)
                    merged.cost = AgentPricing.cost(merged.tokens, model: merged.model) ?? existing.cost
                    records[record.key] = merged
                } else {
                    records[record.key] = record
                }
            case .turnBegan(let date):
                if state.turnStart == nil { state.turnStart = date }
            case .turnEnded:
                state.turnStart = nil
            case .limits(let new):
                if let old = limits[state.kind], old.observed > new.observed { break }
                limits[state.kind] = new
            }
        }
    }

    private func refreshOpenCode(force: Bool) {
        guard let root = roots.first(where: { $0.isDatabase }) else { return }
        let path = root.url.path
        func mtime(_ p: String) -> Date {
            ((try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date) ?? .distantPast
        }
        let stamp = max(mtime(path), mtime(path + "-wal"))
        guard stamp != .distantPast else { return }
        // Re-query on change, and while a turn is open (so it can settle).
        guard force || stamp != openCodeStamp || !openCode.live.isEmpty else { return }
        openCodeStamp = stamp
        openCode = OpenCodeReader.read(database: path, since: Date().addingTimeInterval(-AgentMonitor.horizon))
    }

    /// `~/.claude/sessions/<pid>.json`: Claude Code's registry of running
    /// sessions, with "busy" / "idle". Confirms or closes turns read from logs.
    private func refreshClaudeSessions() {
        guard kinds.contains(.claude) else { return }
        let dir = Self.claudeSessionsDir
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            claudeSessions = [:]
            return
        }
        var found: [String: ClaudeSession] = [:]
        for name in names where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: dir.appending(path: name)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let session = object["sessionId"] as? String,
                  let pid = (object["pid"] as? NSNumber)?.int32Value else { continue }
            // A pid that is gone (and not just someone else's) ended the session.
            guard kill(pid, 0) == 0 || errno == EPERM else { continue }
            let updated = AgentTimestamp.parse(any: object["statusUpdatedAt"]) ?? .distantPast
            found[session] = ClaudeSession(pid: pid, busy: object["status"] as? String == "busy", updated: updated)
        }
        claudeSessions = found
    }

    /// Smoke harness: read the Claude session registry from here instead.
    nonisolated(unsafe) static var claudeSessionsDirOverride: URL?
    private static var claudeSessionsDir: URL {
        claudeSessionsDirOverride
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/sessions")
    }

    /// How long a Codex turn may stay quiet once no Codex CLI is running.
    nonisolated(unsafe) static var codexOrphanQuiet: TimeInterval = 120
    /// How long Claude must have said it is not busy, with the log quiet too.
    nonisolated(unsafe) static var claudeIdleSettle: TimeInterval = 5

    /// Closes turns that are over: idle too long, the agent's process is
    /// gone, or Claude says it is idle.
    private func closeEndedTurns(now: Date) {
        for (path, state) in files where state.turnStart != nil {
            guard let start = state.turnStart else { continue }
            let quiet = now.timeIntervalSince(state.lastActivity ?? start)
            var ended = false
            if state.kind == .claude, !path.contains("/subagents/") {
                if let session = claudeSessions[state.session] {
                    // Busy (a long tool call writes nothing): keep it.
                    if session.busy { ended = false }
                    // Not busy (idle, waiting on you, running a `!` command)
                    // and nothing written since: the reply is done. The
                    // registry can flip before the last log line lands, so
                    // its time is not compared with the turn's start.
                    else {
                        let settle = Self.claudeIdleSettle
                        ended = now.timeIntervalSince(session.updated) >= settle && quiet >= settle
                    }
                } else {
                    // Not registered (older CLI, or it exited).
                    ended = quiet > (registryAvailable ? 30 : AgentMonitor.idleTurn)
                }
            } else if state.kind == .codex, !AgentProcesses.codexRunning {
                // No Codex CLI left: a killed session writes no end. The
                // desktop app runs turns in its daemon, so allow it longer.
                ended = quiet > (AgentProcesses.codexDaemonRunning ? AgentMonitor.idleTurn : Self.codexOrphanQuiet)
            } else {
                ended = quiet > AgentMonitor.idleTurn
            }
            if ended {
                files[path]?.turnStart = nil
                dirty = true
            }
        }
    }

    /// Whether this Claude Code writes the session registry at all.
    private var registryAvailable: Bool {
        FileManager.default.fileExists(atPath: Self.claudeSessionsDir.path)
            && !claudeSessions.isEmpty
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-AgentMonitor.horizon)
        let before = records.count
        records = records.filter { $0.value.date >= cutoff }
        files = files.filter { $0.value.modified >= cutoff || $0.value.turnStart != nil }
        if records.count != before { dirty = true }
    }

    // MARK: Watching

    private func makeWatcher() {
        let dirs = roots.map { $0.isDatabase ? $0.url.deletingLastPathComponent().path : $0.url.path }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !dirs.isEmpty else { return }
        watcher = AgentFSWatcher(paths: dirs, queue: queue) { [weak self] paths in
            self?.changed(paths)
        }
    }

    private func changed(_ paths: [String]) {
        guard running else { return }
        var any = false
        for path in Set(paths) {
            if path.hasSuffix(".jsonl"), let kind = kind(forPath: path) {
                readFile(path, kind: kind)
                any = true
            } else if path.contains("opencode.db") {
                refreshOpenCode(force: false)
                any = true
            }
        }
        if any { scheduleSnapshot() }
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        pollTimer = timer
    }

    private func poll() {
        guard running else { return }
        let now = Date()
        let hot = now.addingTimeInterval(-1800)
        for (path, state) in files where state.turnStart != nil || state.modified > hot {
            readFile(path, kind: state.kind)
        }
        refreshOpenCode(force: false)
        refreshClaudeSessions()
        closeEndedTurns(now: now)
        if now.timeIntervalSince(lastSweep) > 60 {
            sweep()
            if watcher == nil { makeWatcher() }
        }
        if dirty, now.timeIntervalSince(lastSave) > 300 { save() }
        refreshLimitsLocked(force: false)
        scheduleSnapshot()
    }

    // MARK: Plan limits

    /// The Agents page opened (check now unless just checked) or closed.
    func refreshClaudeLimits(visible: Bool) {
        queue.async { [self] in
            pageVisible = visible
            if visible {
                for kind in Self.liveLimitKinds where (limitsFailures[kind] ?? 0) == 0
                    && (nextLimitsCheck[kind] ?? .distantPast).timeIntervalSinceNow > 240 {
                    nextLimitsCheck[kind] = Date()
                }
            }
            refreshLimitsLocked(force: false)
        }
    }

    /// Smoke harness: never ask a CLI for plan limits.
    nonisolated(unsafe) static var limitsDisabled = false

    /// Harnesses whose plan limits are read live from their own CLI.
    private static let liveLimitKinds: [AgentKind] = [.claude, .codex]

    private func refreshLimitsLocked(force: Bool) {
        guard !Self.limitsDisabled, running else { return }
        let now = Date()
        for kind in Self.liveLimitKinds where kinds.contains(kind) && !limitsInFlight.contains(kind) {
            guard force || now >= nextLimitsCheck[kind] ?? .distantPast else { continue }
            // Not before its logs show any use at all.
            guard records.values.contains(where: { $0.kind == kind }) || files.values.contains(where: { $0.kind == kind }) else { continue }
            limitsInFlight.insert(kind)
            let gen = generation
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let fetched: AgentLimits?
                switch kind {
                case .claude:
                    if case .limits(let l) = ClaudeLimitsFetcher.fetch() { fetched = l } else { fetched = nil }
                case .codex:
                    if case .limits(let l) = CodexLimitsFetcher.fetch() { fetched = l } else { fetched = nil }
                case .opencode:
                    fetched = nil
                }
                self?.queue.async {
                    guard let self else { return }
                    self.limitsInFlight.remove(kind)
                    guard gen == self.generation else { return }
                    let base: TimeInterval = self.pageVisible ? 60 : 300
                    if let fetched {
                        self.limits[kind] = fetched
                        self.limitsFailures[kind] = 0
                        self.nextLimitsCheck[kind] = Date().addingTimeInterval(base)
                    } else {
                        let failures = (self.limitsFailures[kind] ?? 0) + 1
                        self.limitsFailures[kind] = failures
                        self.nextLimitsCheck[kind] = Date().addingTimeInterval(min(1800, base * pow(2, Double(failures - 1))))
                    }
                    self.scheduleSnapshot()
                }
            }
        }
    }

    // MARK: Snapshot

    private func scheduleSnapshot() {
        guard !snapshotScheduled else { return }
        snapshotScheduled = true
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.snapshotScheduled = false
            self.buildSnapshot()
        }
    }

    private func buildSnapshot() {
        guard running else { return }
        onSnapshot?(makeSnapshot())
    }

    private func makeSnapshot(now: Date = Date()) -> AgentSnapshot {
        var snapshot = AgentSnapshot()
        snapshot.loaded = true
        let calendar = Calendar.current
        let all = Array(records.values) + openCode.records.filter { _ in kinds.contains(.opencode) }

        // Live turns, with what each has used so far.
        var live: [AgentLiveTurn] = []
        for (path, state) in files {
            guard let start = state.turnStart, !path.contains("/subagents/") else { continue }
            live.append(AgentLiveTurn(
                id: path, kind: state.kind, started: start, lastActivity: state.lastActivity ?? start,
                model: state.model, project: state.project, tokens: AgentTokens(), cost: 0
            ))
        }
        if !live.isEmpty {
            let earliest = live.map(\.started).min() ?? now
            for record in all where record.date >= earliest {
                for i in live.indices where live[i].kind == record.kind
                    && record.session == sessionOf(live[i]) && record.date >= live[i].started {
                    live[i].tokens = live[i].tokens + record.tokens
                    if let c = record.cost, let sum = live[i].cost { live[i].cost = sum + c } else { live[i].cost = nil }
                }
            }
        }
        live += openCode.live.filter { _ in kinds.contains(.opencode) }
        snapshot.live = live.sorted { ($0.kind, $0.started) < ($1.kind, $1.started) }

        // Periods.
        let starts = Dictionary(uniqueKeysWithValues: AgentPeriod.allCases.map { ($0, $0.start(now: now, calendar: calendar)) })
        var summaries: [AgentPeriod: AgentPeriodSummary] = [:]
        var models: [AgentPeriod: [String: AgentBreakdownRow]] = [:]
        var projects: [AgentPeriod: [String: AgentBreakdownRow]] = [:]
        var buckets: [AgentPeriod: [Date: AgentBucket]] = [:]
        for period in AgentPeriod.allCases {
            summaries[period] = AgentPeriodSummary()
            var b: [Date: AgentBucket] = [:]
            if period == .today {
                for h in 0..<24 {
                    let d = calendar.date(byAdding: .hour, value: h, to: starts[period]!)!
                    b[d] = AgentBucket(date: d)
                }
            } else {
                let days = period == .week ? 7 : 30
                for i in 0..<days {
                    let d = calendar.date(byAdding: .day, value: i, to: starts[period]!)!
                    b[d] = AgentBucket(date: d)
                }
            }
            buckets[period] = b
        }
        for record in all {
            snapshot.lastUsed[record.kind] = max(snapshot.lastUsed[record.kind] ?? record.date, record.date)
            for period in AgentPeriod.allCases where record.date >= starts[period]! {
                summaries[period]!.total.add(record)
                summaries[period]!.byKind[record.kind, default: AgentTotals()].add(record)
                let modelName = record.model.isEmpty ? "unknown" : record.model
                models[period, default: [:]][modelName, default: AgentBreakdownRow(name: modelName, kind: record.kind, totals: AgentTotals())].totals.add(record)
                let projectName = record.project.isEmpty ? "—" : record.project
                projects[period, default: [:]][projectName, default: AgentBreakdownRow(name: projectName, kind: nil, totals: AgentTotals())].totals.add(record)
                let key: Date
                if period == .today {
                    key = calendar.dateInterval(of: .hour, for: record.date)?.start ?? record.date
                } else {
                    key = calendar.startOfDay(for: record.date)
                }
                buckets[period]![key, default: AgentBucket(date: key)].cost[record.kind, default: 0] += record.cost ?? 0
                buckets[period]![key, default: AgentBucket(date: key)].tokens[record.kind, default: 0] += record.tokens.total
            }
        }
        for period in AgentPeriod.allCases {
            let rank: (AgentBreakdownRow, AgentBreakdownRow) -> Bool = {
                $0.totals.cost != $1.totals.cost ? $0.totals.cost > $1.totals.cost : $0.totals.tokens.total > $1.totals.tokens.total
            }
            summaries[period]!.models = Array((models[period] ?? [:]).values.sorted(by: rank).prefix(5))
            summaries[period]!.projects = Array((projects[period] ?? [:]).values.sorted(by: rank).prefix(5))
            summaries[period]!.buckets = (buckets[period] ?? [:]).values.sorted { $0.date < $1.date }
        }
        snapshot.periods = summaries
        for state in files.values {
            if let last = state.lastActivity {
                snapshot.lastUsed[state.kind] = max(snapshot.lastUsed[state.kind] ?? last, last)
            }
        }
        if let last = openCode.lastActivity { snapshot.lastUsed[.opencode] = max(snapshot.lastUsed[.opencode] ?? last, last) }
        snapshot.kindsPresent = Set(files.values.map(\.kind))
            .union(openCode.records.isEmpty && openCodeStamp == .distantPast ? [] : [.opencode])
            .union(limits.keys)
            .intersection(kinds)
        snapshot.limits = limits.filter { kinds.contains($0.key) }
        return snapshot
    }

    private func sessionOf(_ turn: AgentLiveTurn) -> String {
        files[turn.id]?.session ?? ""
    }

    // MARK: Cache

    private struct Cache: Codable {
        var version = 1
        var files: [String: AgentFileState]
        var records: [AgentUsageRecord]
        var limits: [AgentKind: AgentLimits]
    }

    private static var cacheURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              ProcessInfo.processInfo.environment["HIPSHOT_AGENT_ROOTS"] == nil, rootsOverride == nil else { return nil }
        return support.appending(path: AppPaths.supportFolderName).appending(path: "agent-usage.json")
    }

    private func loadCache() {
        guard let url = Self.cacheURL, let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == 1 else { return }
        files = cache.files
        records = Dictionary(cache.records.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        limits = cache.limits
        // Open turns from before the relaunch are re-judged by the poll.
    }

    private func save() {
        guard let url = Self.cacheURL else { return }
        lastSave = Date()
        dirty = false
        let cache = Cache(files: files, records: Array(records.values), limits: limits)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - FSEvents

/// File-level FSEvents for a set of folders, delivered on `queue`.
final class AgentFSWatcher {
    private var stream: FSEventStreamRef?
    private let box: Box

    private final class Box {
        let handler: ([String]) -> Void
        init(_ handler: @escaping ([String]) -> Void) { self.handler = handler }
    }

    init?(paths: [String], queue: DispatchQueue, handler: @escaping ([String]) -> Void) {
        box = Box(handler)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self)
            box.handler((0..<count).compactMap { array[$0] as? String })
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

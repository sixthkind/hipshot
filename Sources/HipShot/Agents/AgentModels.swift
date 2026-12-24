import AppKit
import SwiftUI

/// The coding harnesses whose local logs HipShot reads. Order matters: it is
/// the order glyphs are drawn in, and the first live kind tints the reading.
enum AgentKind: String, Codable, CaseIterable, Identifiable, Comparable {
    case claude, codex, opencode

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        }
    }

    var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        }
    }

    /// SF Symbols in the spirit of each harness: Claude's starburst, Codex's
    /// code braces, OpenCode's terminal prompt.
    var symbol: String {
        switch self {
        case .claude: "asterisk"
        case .codex: "curlybraces"
        case .opencode: "chevron.forward.square"
        }
    }

    /// On black (the notch, its band): salmon, white, periwinkle.
    var nsColor: NSColor {
        switch self {
        case .claude: NSColor(srgbRed: 1.0, green: 0.55, blue: 0.47, alpha: 1)
        case .codex: NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1)
        case .opencode: NSColor(srgbRed: 0.65, green: 0.62, blue: 1.0, alpha: 1)
        }
    }

    /// Light appearance: the same hues deep enough to read on white (Codex's
    /// white becomes graphite).
    private var lightNSColor: NSColor {
        switch self {
        case .claude: NSColor(srgbRed: 0.90, green: 0.40, blue: 0.33, alpha: 1)
        case .codex: NSColor(srgbRed: 0.24, green: 0.24, blue: 0.27, alpha: 1)
        case .opencode: NSColor(srgbRed: 0.42, green: 0.38, blue: 0.92, alpha: 1)
        }
    }

    /// Follows the view's appearance. Use `islandColor` on the notch's black.
    var color: Color {
        let dark = nsColor, light = lightNSColor
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    var islandColor: Color { Color(nsColor: nsColor) }

    private var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (lhs: AgentKind, rhs: AgentKind) -> Bool { lhs.order < rhs.order }

    /// Settings › Monitor: per-harness switch.
    var enabledKey: String { "agentKindEnabled." + rawValue }
    var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
}

/// Token counts of one response. `input` never includes cache reads/writes.
struct AgentTokens: Codable, Equatable {
    var input = 0
    var cacheWrite = 0
    /// Part of `cacheWrite` written with the 1-hour lifetime (Claude).
    var cacheWriteLong = 0
    var cacheRead = 0
    var output = 0
    var reasoning = 0

    var total: Int { input + cacheWrite + cacheRead + output }
    /// What the model wrote: output plus any reasoning counted apart from it.
    var written: Int { output + reasoning }

    /// Streamed copies of one response repeat its usage, growing: keep the largest.
    func merged(with other: AgentTokens) -> AgentTokens {
        AgentTokens(
            input: max(input, other.input), cacheWrite: max(cacheWrite, other.cacheWrite),
            cacheWriteLong: max(cacheWriteLong, other.cacheWriteLong), cacheRead: max(cacheRead, other.cacheRead),
            output: max(output, other.output), reasoning: max(reasoning, other.reasoning)
        )
    }

    static func + (lhs: AgentTokens, rhs: AgentTokens) -> AgentTokens {
        AgentTokens(
            input: lhs.input + rhs.input, cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
            cacheWriteLong: lhs.cacheWriteLong + rhs.cacheWriteLong, cacheRead: lhs.cacheRead + rhs.cacheRead,
            output: lhs.output + rhs.output, reasoning: lhs.reasoning + rhs.reasoning
        )
    }
}

/// One billed model response.
struct AgentUsageRecord: Codable, Equatable {
    var key: String
    var kind: AgentKind
    var date: Date
    var model: String
    var project: String
    var session: String
    var tokens: AgentTokens
    /// USD at API list price; nil when the model is not in the price table.
    var cost: Double?
}

/// One plan limit window (Claude 5-hour / weekly, Codex primary / secondary).
struct AgentLimitWindow: Codable, Equatable, Identifiable {
    enum Span: String, Codable { case session, weekly, monthly, other }
    var id: String
    var span: Span
    var minutes: Int
    var usedPercent: Double
    var resetsAt: Date?
    /// Narrower scope, e.g. "Opus" for a model-specific weekly window.
    var scope: String?

    var label: String {
        let base: String
        switch span {
        case .session: base = minutes == 300 ? "5-hour" : "Session"
        case .weekly: base = "Weekly"
        case .monthly: base = "Monthly"
        case .other: base = minutes >= 1440 ? "\(minutes / 1440)-day" : "\(max(1, minutes / 60))-hour"
        }
        return scope.map { "\(base) · \($0)" } ?? base
    }

    static func span(forMinutes minutes: Int) -> Span {
        switch minutes {
        case ...720: .session
        case 8640...11520: .weekly
        case 40320...44640: .monthly
        default: .other
        }
    }
}

struct AgentLimits: Codable, Equatable {
    var windows: [AgentLimitWindow]
    var plan: String?
    var observed: Date
}

/// A turn an agent is working on right now: from the prompt to the end of the reply.
struct AgentLiveTurn: Identifiable, Equatable {
    var id: String
    var kind: AgentKind
    var started: Date
    var lastActivity: Date
    var model: String
    var project: String
    var tokens: AgentTokens
    var cost: Double?
}

enum AgentPeriod: String, CaseIterable, Identifiable {
    case today, week, month
    var id: String { rawValue }

    var label: String {
        switch self {
        case .today: "Today"
        case .week: "7 days"
        case .month: "30 days"
        }
    }

    func start(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .today: return today
        case .week: return calendar.date(byAdding: .day, value: -6, to: today) ?? today
        case .month: return calendar.date(byAdding: .day, value: -29, to: today) ?? today
        }
    }
}

struct AgentTotals: Equatable {
    var tokens = AgentTokens()
    var cost: Double = 0
    /// Some responses used a model without a price: the cost is a lower bound.
    var unpriced = false
    var responses = 0

    mutating func add(_ record: AgentUsageRecord) {
        tokens = tokens + record.tokens
        if let c = record.cost { cost += c } else { unpriced = true }
        responses += 1
    }

    /// Share of input-side tokens served from the cache.
    var cachedShare: Double {
        let inputSide = tokens.input + tokens.cacheWrite + tokens.cacheRead
        return inputSide > 0 ? Double(tokens.cacheRead) / Double(inputSide) : 0
    }
}

struct AgentBreakdownRow: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var kind: AgentKind?
    var totals: AgentTotals
}

struct AgentBucket: Identifiable, Equatable {
    var id: Date { date }
    var date: Date
    var cost: [AgentKind: Double] = [:]
    var tokens: [AgentKind: Int] = [:]
}

struct AgentPeriodSummary: Equatable {
    var total = AgentTotals()
    var byKind: [AgentKind: AgentTotals] = [:]
    var models: [AgentBreakdownRow] = []
    var projects: [AgentBreakdownRow] = []
    /// Hourly for today, daily otherwise.
    var buckets: [AgentBucket] = []
}

struct AgentSnapshot: Equatable {
    var periods: [AgentPeriod: AgentPeriodSummary] = [:]
    var limits: [AgentKind: AgentLimits] = [:]
    var live: [AgentLiveTurn] = []
    var lastUsed: [AgentKind: Date] = [:]
    /// Kinds with any logs on disk (whether or not they were used lately).
    var kindsPresent: Set<AgentKind> = []
    /// The first full read has finished.
    var loaded = false

    /// Distinct live kinds, in kind order.
    var liveKinds: [AgentKind] { Array(Set(live.map(\.kind))).sorted() }
}

// MARK: - Formatting

enum AgentFormat {
    static func cost(_ value: Double, partial: Bool = false) -> String {
        let prefix = partial ? "≥ " : ""
        if value >= 1000 { return prefix + String(format: "$%.0f", value) }
        if value >= 100 { return prefix + String(format: "$%.0f", value) }
        if value >= 0.995 || value == 0 { return prefix + String(format: "$%.2f", value) }
        return prefix + String(format: "$%.2f", max(value, 0.01))
    }

    static func tokens(_ count: Int) -> String {
        let value = Double(count)
        switch count {
        case ..<1000: return "\(count)"
        case ..<10_000: return String(format: "%.1fK", value / 1000)
        case ..<1_000_000: return String(format: "%.0fK", value / 1000)
        case ..<10_000_000: return String(format: "%.1fM", value / 1_000_000)
        case ..<1_000_000_000: return String(format: "%.0fM", value / 1_000_000)
        default: return String(format: "%.1fB", value / 1_000_000_000)
        }
    }

    /// "4:07" or "1:02:07".
    static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// "2h 13m" / "4d 3h" until `date`.
    static func countdown(to date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(date.timeIntervalSince(now)))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(m, 1))m"
    }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(date))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86400 { return "\(Int(s / 3600))h ago" }
        return "\(Int(s / 86400))d ago"
    }
}

/// ISO 8601 timestamps as the harnesses write them (with or without fractions).
enum AgentTimestamp {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ string: String) -> Date? {
        fractional.date(from: string) ?? plain.date(from: string)
    }

    /// A JSON value that is an ISO string, or seconds / milliseconds since 1970.
    static func parse(any value: Any?) -> Date? {
        if let s = value as? String { return parse(s) }
        if let n = value as? NSNumber {
            let v = n.doubleValue
            guard v > 0 else { return nil }
            return Date(timeIntervalSince1970: v > 1e11 ? v / 1000 : v)
        }
        return nil
    }
}

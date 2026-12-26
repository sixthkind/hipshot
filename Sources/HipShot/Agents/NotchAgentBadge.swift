import SwiftUI

/// What the indicator's right wing reads (Settings › Monitor).
enum AgentIndicatorReading: String, CaseIterable, Identifiable {
    case elapsed, tokens, cost
    var id: String { rawValue }

    static let key = "agentIndicatorReading"
    static var current: AgentIndicatorReading {
        AgentIndicatorReading(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .elapsed
    }

    var label: String {
        switch self {
        case .elapsed: "Time working"
        case .tokens: "Tokens written"
        case .cost: "Cost (API value)"
        }
    }
}

/// The running-agent indicator, shared by the closed island's wings
/// (NotchActivityIndicator) and the open panel's notch band (below).
enum AgentIndicator {
    static let enabledKey = "agentIndicatorEnabled"
    static var isEnabled: Bool {
        AgentMonitor.isEnabled && (UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true)
    }

    /// The right wing's text for these live turns.
    static func reading(_ live: [AgentLiveTurn], mode: AgentIndicatorReading, now: Date = Date()) -> String {
        guard !live.isEmpty else { return "" }
        switch mode {
        case .elapsed:
            let start = live.map(\.started).min() ?? now
            return AgentFormat.elapsed(now.timeIntervalSince(start))
        case .tokens:
            return AgentFormat.tokens(live.reduce(0) { $0 + $1.tokens.written })
        case .cost:
            let partial = live.contains { $0.cost == nil }
            return AgentFormat.cost(live.reduce(0) { $0 + ($1.cost ?? 0) }, partial: partial)
                .replacingOccurrences(of: "≥ ", with: "≥")
        }
    }

    /// The tint of the first live kind (kind order).
    static func tint(_ live: [AgentLiveTurn]) -> AgentKind? {
        live.map(\.kind).min()
    }

    /// The text with every digit as "0": its width only changes when a digit
    /// is added, so the wing does not twitch every second.
    static func shape(_ text: String) -> String {
        String(text.map { $0.isNumber ? "0" : $0 })
    }

    static func glyphSize(count: Int) -> CGFloat { count > 1 ? 11 : 13 }
}

/// A harness glyph that breathes while its agent works.
struct BreathingAgentGlyph: View {
    var kind: AgentKind
    var size: CGFloat
    /// Drawn on the notch's black, whatever the appearance.
    var onBlack = false
    @State private var breath = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(onBlack ? kind.islandColor : kind.color)
            // Scoped to these two, never `withAnimation` — see WaitingIndicator.pulse.
            .animation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                $0.scaleEffect(reduceMotion || breath ? 1 : 0.84)
                    .opacity(reduceMotion || breath ? 1 : 0.7)
            }
            .frame(width: size * 1.45, height: size * 1.45)
            .onAppear {
                guard !reduceMotion else { return }
                breath = true
            }
            .help("\(kind.displayName) is working")
    }
}

/// Open notch panel, left of the notch: one glyph per working harness.
struct NotchAgentGlyphs: View {
    @ObservedObject private var monitor = AgentMonitor.shared
    @AppStorage(AgentIndicator.enabledKey) private var enabled = true

    var body: some View {
        let kinds = monitor.snapshot.liveKinds
        if enabled, !kinds.isEmpty {
            HStack(spacing: 2) {
                ForEach(kinds) { kind in
                    BreathingAgentGlyph(kind: kind, size: AgentIndicator.glyphSize(count: kinds.count), onBlack: true)
                }
            }
            .padding(.trailing, 10)
            .fixedSize()
            .layoutPriority(1)
            .transition(.opacity)
        }
    }
}

/// Open notch panel, right of the notch: elapsed time (or tokens / cost).
struct NotchAgentReading: View {
    @ObservedObject private var monitor = AgentMonitor.shared
    @AppStorage(AgentIndicator.enabledKey) private var enabled = true
    @AppStorage(AgentIndicatorReading.key) private var readingRaw = AgentIndicatorReading.elapsed.rawValue

    var body: some View {
        let live = monitor.snapshot.live
        if enabled, let tint = AgentIndicator.tint(live) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let mode = AgentIndicatorReading(rawValue: readingRaw) ?? .elapsed
                Text(AgentIndicator.reading(live, mode: mode, now: context.date))
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(tint.islandColor)
                    .lineLimit(1)
            }
            .padding(.leading, 10)
            .fixedSize()
            .layoutPriority(1)
            .help(live.map { "\($0.kind.displayName) — \($0.project.isEmpty ? "working" : $0.project)" }.joined(separator: "\n"))
            .transition(.opacity)
        }
    }
}

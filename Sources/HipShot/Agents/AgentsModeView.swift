import Charts
import SwiftUI

/// Agents mode: what Claude Code, Codex and OpenCode have been doing, read
/// from their local logs. Grouped sections in HipShot's own chrome (glass
/// cards in the window style, quiet panels on the island's black), top to
/// bottom: each harness with its plan limits,
/// what is working now, what the period cost (with the last four weeks day
/// by day), activity over the period, and the top models and projects.
struct AgentsModeView: View {
    @Binding var period: AgentPeriod
    @ObservedObject private var monitor = AgentMonitor.shared
    @AppStorage(AgentMonitor.enabledKey) private var enabled = true
    @Environment(\.islandStyle) private var island

    private var snapshot: AgentSnapshot { monitor.snapshot }
    private var summary: AgentPeriodSummary { snapshot.periods[period] ?? AgentPeriodSummary() }
    /// Kinds with anything to show, in kind order.
    private var kinds: [AgentKind] {
        snapshot.kindsPresent.union(snapshot.limits.keys).union(snapshot.live.map(\.kind)).sorted()
    }

    var body: some View {
        Group {
            if !enabled {
                emptyState(title: "Agent monitoring is off",
                           detail: "Turn on Settings › Monitor › Monitor coding agents to see Claude Code, Codex and OpenCode usage here.")
            } else if !snapshot.loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if kinds.isEmpty {
                emptyState(title: "No coding agents found",
                           detail: "HipShot reads the local logs of Claude Code (~/.claude/projects), Codex (~/.codex/sessions) and OpenCode (~/.local/share/opencode). Use one and it shows up here.")
            } else {
                content
            }
        }
        .onAppear { monitor.pageVisible = true }
        .onDisappear { monitor.pageVisible = false }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                AgentSection(title: "Harnesses") {
                    AgentPanel {
                        VStack(spacing: 0) {
                            ForEach(Array(kinds.enumerated()), id: \.element) { index, kind in
                                if index > 0 { Divider().opacity(0.5).padding(.leading, 48) }
                                HarnessRow(
                                    kind: kind,
                                    limits: snapshot.limits[kind],
                                    totals: summary.byKind[kind],
                                    working: snapshot.liveKinds.contains(kind),
                                    lastUsed: snapshot.lastUsed[kind]
                                )
                            }
                        }
                    }
                }
                if !snapshot.live.isEmpty {
                    AgentSection(title: "Working now", trailing: "\(snapshot.live.count)") {
                        AgentPanel { LiveList(live: snapshot.live) }
                    }
                }
                AgentSection(title: "API value · \(period.label)") {
                    AgentPanel(padding: 12) {
                        SpendHeader(summary: summary, kinds: kinds,
                                    days: Array((snapshot.periods[.month]?.buckets ?? []).suffix(DailySquares.days)))
                    }
                }
                ActivitySection(period: period, summary: summary, kinds: kinds)
                TopSection(summary: summary)
                Text("Costs are API list prices for the tokens used; a subscription does not bill them.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, island ? 6 : 2)
            .padding(.bottom, 14)
        }
        .scrollIndicators(.never)
    }

    private func emptyState(title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Chrome

/// A grouped section: a small header above its content, as in Settings.
private struct AgentSection<Content: View>: View {
    var title: String
    var trailing: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            content
        }
    }
}

/// The panel behind a section: the app's glass card in the window style;
/// on the island's black, a faint fill and hairline instead of a shadow.
private struct AgentPanel<Content: View>: View {
    var padding: CGFloat = 0
    @ViewBuilder var content: Content
    @Environment(\.islandStyle) private var island

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let inner = content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
        if island {
            inner
                .background(Color.white.opacity(0.055), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5))
        } else {
            inner.glassCard(shape)
        }
    }
}

private func limitTint(_ used: Double, kind: AgentKind) -> Color {
    used >= 95 ? .red : used >= 80 ? .orange : kind.color
}

// MARK: - Spend header

/// The period's API value, large, with a split by harness beneath.
private struct SpendHeader: View {
    var summary: AgentPeriodSummary
    var kinds: [AgentKind]
    /// The last four weeks, one bucket a day, oldest first.
    var days: [AgentBucket]

    var body: some View {
        let total = summary.total
        let priced = kinds.filter { (summary.byKind[$0]?.cost ?? 0) > 0 }
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .lastTextBaseline, spacing: 10) {
                Text(AgentFormat.cost(total.cost, partial: total.unpriced))
                    .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    stat(AgentFormat.tokens(total.tokens.total), "tokens")
                    stat("\(Int((total.cachedShare * 100).rounded()))%", "from cache")
                }
            }
            if !priced.isEmpty {
                GeometryReader { g in
                    let gap: CGFloat = 3
                    let width = g.size.width - gap * CGFloat(priced.count - 1)
                    HStack(spacing: gap) {
                        ForEach(priced) { kind in
                            Capsule()
                                .fill(kind.color)
                                .frame(width: max(3, width * (summary.byKind[kind]!.cost / total.cost)))
                        }
                    }
                }
                .frame(height: 6)
                HStack(spacing: 12) {
                    ForEach(priced) { kind in
                        HStack(spacing: 4) {
                            Image(systemName: kind.symbol)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(kind.color)
                            Text(kind.shortName)
                                .foregroundStyle(.secondary)
                            Text(AgentFormat.cost(summary.byKind[kind]!.cost, partial: summary.byKind[kind]!.unpriced))
                                .monospacedDigit()
                        }
                        .font(.system(size: 10.5, weight: .medium))
                    }
                }
            }
            if !days.isEmpty {
                DailySquares(days: days, kinds: kinds)
                    .padding(.top, 4)
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(value).font(.system(size: 12, weight: .semibold).monospacedDigit())
            Text(label).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
    }
}

/// The last four weeks as a row of squares, one a day: brighter for a
/// day that cost more, in the colour of the harness that cost most that
/// day; today is outlined. Hover for the day and its cost.
struct DailySquares: View {
    static let days = 28
    var days: [AgentBucket]
    var kinds: [AgentKind]
    @State private var hovered: Date?

    var body: some View {
        let costs = days.map { $0.cost.values.reduce(0, +) }
        let peak = max(costs.max() ?? 0, 0.000_001)
        let total = costs.reduce(0, +)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(caption(costs))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .contentTransition(.identity)
                Spacer(minLength: 6)
                Text(AgentFormat.cost(total))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            // Equal shares of the width, each as tall as it is wide.
            HStack(spacing: 3) {
                ForEach(Array(days.enumerated()), id: \.element.date) { index, day in
                    square(day, cost: costs[index], peak: peak)
                }
            }
        }
    }

    private func square(_ day: AgentBucket, cost: Double, peak: Double) -> some View {
        let today = Calendar.current.isDateInToday(day.date)
        let lead = kinds.max { (day.cost[$0] ?? 0) < (day.cost[$1] ?? 0) }
        // Square root, so a cheap day still shows next to an expensive one.
        let level = cost > 0 ? 0.25 + 0.75 * (cost / peak).squareRoot() : 0
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        return shape
            .fill(cost > 0 ? (lead ?? .claude).color.opacity(level) : Color.primary.opacity(0.08))
            .overlay(shape.strokeBorder(Color.primary.opacity(today ? 0.55 : 0), lineWidth: 1))
            .overlay(shape.strokeBorder(Color.primary.opacity(hovered == day.date ? 0.8 : 0), lineWidth: 1.2))
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = day.date } else if hovered == day.date { hovered = nil }
            }
            .help("\(day.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))) · \(AgentFormat.cost(cost))")
    }

    private func caption(_ costs: [Double]) -> String {
        if let hovered, let index = days.firstIndex(where: { $0.date == hovered }) {
            return "\(hovered.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))) · \(AgentFormat.cost(costs[index]))"
        }
        return "Last \(days.count / 7) weeks"
    }
}

// MARK: - Working now

/// One row per running turn, each with its little robot at work.
private struct LiveList: View {
    var live: [AgentLiveTurn]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(spacing: 0) {
                ForEach(Array(live.prefix(4).enumerated()), id: \.element.id) { index, turn in
                    if index > 0 { Divider().opacity(0.5).padding(.leading, 48) }
                    row(turn, now: context.date)
                }
                if live.count > 4 {
                    Divider().opacity(0.5).padding(.leading, 48)
                    Text("+\(live.count - 4) more")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 48)
                        .padding(.vertical, 7)
                }
            }
        }
    }

    private func row(_ turn: AgentLiveTurn, now: Date) -> some View {
        HStack(spacing: 10) {
            AgentRobot(kind: turn.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(turn.project.isEmpty ? turn.kind.displayName : turn.project)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text([turn.model.isEmpty ? turn.kind.shortName : turn.model,
                      "\(AgentFormat.tokens(turn.tokens.written)) written",
                      turn.cost.map { AgentFormat.cost($0) }].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(AgentFormat.elapsed(now.timeIntervalSince(turn.started)))
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(turn.kind.color)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// A little robot in its harness's colour: a slow antenna light, eyes that
/// glance around now and then and blink once in a while, the harness's mark
/// on its corner. Each robot keeps its own random rhythm. Still with Reduce
/// Motion.
struct AgentRobot: View {
    var kind: AgentKind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gaze = CGSize.zero
    @State private var blink = false

    /// Where it might glance: left, right, up either side, down.
    private static let glances: [CGSize] = [
        CGSize(width: -1.6, height: 0), CGSize(width: 1.6, height: 0),
        CGSize(width: -1.2, height: -0.8), CGSize(width: 1.2, height: -0.8),
        CGSize(width: 0, height: 0.7),
    ]

    var body: some View {
        let tint = kind.color
        VStack(spacing: 0) {
            // Antenna: a light on a stalk.
            Circle()
                .fill(tint)
                .frame(width: 4, height: 4)
                .phaseAnimator(reduceMotion ? [1.0] : [1.0, 0.55]) { light, phase in
                    light.opacity(phase).shadow(color: tint.opacity(phase * 0.7), radius: 2)
                } animation: { _ in .easeInOut(duration: 1.8) }
            Rectangle().fill(tint.opacity(0.7)).frame(width: 1.2, height: 3)
            // Head, with ears either side.
            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1).fill(tint.opacity(0.7)).frame(width: 2, height: 6)
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(tint.opacity(0.16))
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(tint, lineWidth: 1.3)
                    HStack(spacing: 5) {
                        eye
                        eye
                    }
                    .scaleEffect(x: 1, y: blink ? 0.12 : 1)
                    .offset(x: gaze.width, y: gaze.height - 1)
                    Capsule().fill(tint.opacity(0.8)).frame(width: 6, height: 1.3).offset(y: 4.5)
                }
                .frame(width: 22, height: 17)
                RoundedRectangle(cornerRadius: 1).fill(tint.opacity(0.7)).frame(width: 2, height: 6)
            }
        }
        .frame(width: 26, height: 26)
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: kind.symbol)
                .font(.system(size: 6.5, weight: .heavy))
                .foregroundStyle(tint)
                .frame(width: 11, height: 11)
                .background(Circle().fill(.background))
                .overlay(Circle().strokeBorder(tint.opacity(0.5), lineWidth: 0.6))
                .offset(x: 3, y: 2)
        }
        .help("\(kind.displayName) is working")
        .task { await idle() }
    }

    /// Mostly still; every few seconds a glance (held a moment, then back)
    /// or, less often, a blink — now and then a double one.
    private func idle() async {
        guard !reduceMotion else { return }
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .seconds(Double.random(in: 2.5...6)))) != nil else { return }
            let roll = Double.random(in: 0..<1)
            if roll < 0.6 {
                withAnimation(.easeInOut(duration: 0.22)) { gaze = Self.glances.randomElement()! }
                guard (try? await Task.sleep(for: .seconds(Double.random(in: 0.8...2)))) != nil else { return }
                withAnimation(.easeInOut(duration: 0.3)) { gaze = .zero }
            } else {
                await blinkOnce()
                if roll > 0.9 {
                    try? await Task.sleep(for: .milliseconds(160))
                    await blinkOnce()
                }
            }
        }
    }

    private func blinkOnce() async {
        withAnimation(.easeIn(duration: 0.06)) { blink = true }
        try? await Task.sleep(for: .milliseconds(90))
        withAnimation(.easeOut(duration: 0.09)) { blink = false }
    }

    private var eye: some View {
        Capsule().fill(kind.color).frame(width: 3, height: 4.5)
    }
}

// MARK: - Harnesses

/// A harness: its glyph, when it was last used, and a bar per plan limit
/// (or, with no limits known, what it cost in the period).
private struct HarnessRow: View {
    var kind: AgentKind
    var limits: AgentLimits?
    var totals: AgentTotals?
    var working: Bool
    var lastUsed: Date?

    var body: some View {
        // Bars on the right when the row is wide enough; beneath the name,
        // full width, when it is not.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                tile
                label.fixedSize()
                Spacer(minLength: 16)
                trailing.frame(width: bars.isEmpty ? nil : 200)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    tile
                    label
                    Spacer(minLength: 8)
                    if bars.isEmpty { trailing }
                }
                if !bars.isEmpty { trailing.padding(.leading, 36) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var tile: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(kind.color)
            .frame(width: 26, height: 26)
            .background(kind.color.opacity(0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(kind.displayName).font(.system(size: 12, weight: .semibold))
                if let plan = limits?.plan {
                    Text(plan)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                }
            }
            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(working ? AnyShapeStyle(kind.color) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if !bars.isEmpty {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(bars) { LimitBar(window: $0, kind: kind) }
            }
        } else if let totals {
            VStack(alignment: .trailing, spacing: 1) {
                Text(AgentFormat.cost(totals.cost, partial: totals.unpriced))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Text("\(AgentFormat.tokens(totals.tokens.total)) tokens")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    /// The session window and the most-used longer one (weekly, or monthly).
    private var bars: [AgentLimitWindow] {
        guard let limits else { return [] }
        let session = limits.windows.first { $0.span == .session }
        let longer = limits.windows.filter { $0.span != .session }.max { $0.usedPercent < $1.usedPercent }
        return [session, longer].compactMap { $0 }
    }

    private var subtitle: String {
        var parts: [String] = []
        if working {
            parts.append("Working")
        } else if let lastUsed {
            parts.append("Used \(AgentFormat.relative(lastUsed))")
        } else {
            parts.append("Not used lately")
        }
        // The fullest window's reset is the one worth knowing.
        if let fullest = bars.max(by: { $0.usedPercent < $1.usedPercent }), let resets = fullest.resetsAt {
            parts.append("\(fullest.label) resets in \(AgentFormat.countdown(to: resets))")
        }
        return parts.joined(separator: " · ")
    }
}

/// A plan limit as a bar: the share used, with a tick for how much of the
/// window has passed to pace against.
private struct LimitBar: View {
    var window: AgentLimitWindow
    var kind: AgentKind

    var body: some View {
        let tint = limitTint(window.usedPercent, kind: kind)
        HStack(spacing: 7) {
            Text(shortLabel)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                // Room for the longest label ("Monthly") so the bars line up.
                .frame(minWidth: 44, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(tint)
                        .frame(width: max(5, g.size.width * min(1, window.usedPercent / 100)))
                    if let pace {
                        Capsule().fill(Color.primary.opacity(0.55))
                            .frame(width: 1.5, height: 9)
                            .offset(x: g.size.width * pace - 0.75)
                    }
                }
                .frame(height: 5)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 9)
            Text("\(Int(window.usedPercent.rounded()))%")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(tint)
                .frame(width: 32, alignment: .trailing)
        }
        .help("\(window.label): \(Int(window.usedPercent.rounded()))% used"
              + (window.resetsAt.map { ", resets in \(AgentFormat.countdown(to: $0))" } ?? ""))
    }

    private var shortLabel: String {
        switch window.span {
        case .session: "\(max(1, window.minutes / 60))-hour"
        case .weekly: "Weekly"
        case .monthly: "Monthly"
        case .other: window.label
        }
    }

    private var pace: Double? {
        guard let resets = window.resetsAt, window.minutes > 0 else { return nil }
        let length = Double(window.minutes) * 60
        let left = resets.timeIntervalSinceNow
        guard left > 0, left <= length else { return nil }
        return 1 - left / length
    }
}

// MARK: - Activity

/// API value over the period: one soft line per harness, hover for a bucket.
private struct ActivitySection: View {
    var period: AgentPeriod
    var summary: AgentPeriodSummary
    var kinds: [AgentKind]
    @State private var hovered: Date?

    private struct Point: Identifiable {
        var id: String { "\(date.timeIntervalSince1970)-\(kind.rawValue)" }
        var date: Date
        var kind: AgentKind
        var cost: Double
    }

    private var points: [Point] {
        summary.buckets.flatMap { bucket in
            kinds.map { Point(date: bucket.date, kind: $0, cost: bucket.cost[$0] ?? 0) }
        }
    }

    private var unit: Calendar.Component { period == .today ? .hour : .day }

    private var hoveredBucket: AgentBucket? {
        guard let hovered else { return nil }
        return summary.buckets.first { Calendar.current.isDate($0.date, equalTo: hovered, toGranularity: unit) }
    }

    private var caption: String {
        if let bucket = hoveredBucket {
            let style: Date.FormatStyle = period == .today
                ? .dateTime.hour()
                : .dateTime.weekday(.abbreviated).day().month(.abbreviated)
            return "\(bucket.date.formatted(style)) · \(AgentFormat.cost(bucket.cost.values.reduce(0, +)))"
        }
        return period == .today ? "by hour" : "by day"
    }

    var body: some View {
        AgentSection(title: "Activity", trailing: caption) {
            AgentPanel(padding: 12) {
                Chart {
                    ForEach(points) { point in
                        AreaMark(
                            x: .value("Time", point.date, unit: unit),
                            y: .value("Cost", point.cost),
                            stacking: .unstacked
                        )
                        .foregroundStyle(by: .value("Agent", point.kind.shortName))
                        .opacity(0.16)
                        .interpolationMethod(.monotone)
                        LineMark(
                            x: .value("Time", point.date, unit: unit),
                            y: .value("Cost", point.cost),
                            series: .value("Agent", point.kind.shortName)
                        )
                        .foregroundStyle(by: .value("Agent", point.kind.shortName))
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    }
                    if let bucket = hoveredBucket {
                        RuleMark(x: .value("Time", bucket.date, unit: unit))
                            .foregroundStyle(Color.primary.opacity(0.25))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    }
                }
                .chartForegroundStyleScale(domain: kinds.map(\.shortName), range: kinds.map(\.color))
                .chartLegend(.hidden)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                        AxisValueLabel {
                            if let v = value.as(Double.self) { Text(v >= 1 ? String(format: "$%.0f", v) : String(format: "$%.2f", v)) }
                        }
                        .font(.system(size: 8.5))
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: period == .week ? 7 : 5)) { _ in
                        AxisValueLabel(format: period == .today ? .dateTime.hour() : .dateTime.day().month(.defaultDigits))
                            .font(.system(size: 8.5))
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { _ in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location): hovered = proxy.value(atX: location.x, as: Date.self)
                                case .ended: hovered = nil
                                }
                            }
                    }
                }
                .frame(height: 104)
            }
        }
    }
}

// MARK: - Top models / projects

/// Models and Projects as two cards side by side, stacked when narrow.
private struct TopSection: View {
    var summary: AgentPeriodSummary

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                BreakdownList(title: "Models", rows: summary.models).frame(minWidth: 230)
                BreakdownList(title: "Projects", rows: summary.projects).frame(minWidth: 230)
            }
            VStack(spacing: 18) {
                BreakdownList(title: "Models", rows: summary.models)
                BreakdownList(title: "Projects", rows: summary.projects)
            }
        }
    }
}

private struct BreakdownList: View {
    var title: String
    var rows: [AgentBreakdownRow]

    var body: some View {
        AgentSection(title: title) {
            AgentPanel {
                if rows.isEmpty {
                    Text("Nothing in this period")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    let top = Array(rows.prefix(5))
                    let maxCost = max(top.map(\.totals.cost).max() ?? 0, 0.000_001)
                    let maxTokens = max(top.map(\.totals.tokens.total).max() ?? 0, 1)
                    VStack(spacing: 0) {
                        ForEach(Array(top.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { Divider().opacity(0.5).padding(.leading, 12) }
                            let share = row.totals.cost > 0 ? row.totals.cost / maxCost : Double(row.totals.tokens.total) / Double(maxTokens)
                            line(row, share: share)
                        }
                    }
                }
            }
        }
    }

    /// Name and value over a hairline bar of its share, in its harness colour.
    private func line(_ row: AgentBreakdownRow, share: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let kind = row.kind {
                    Image(systemName: kind.symbol)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(kind.color)
                        .frame(width: 12)
                }
                Text(row.name).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(row.totals.cost > 0 || !row.totals.unpriced
                     ? AgentFormat.cost(row.totals.cost, partial: row.totals.unpriced)
                     : AgentFormat.tokens(row.totals.tokens.total))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            }
            GeometryReader { g in
                Capsule()
                    .fill((row.kind?.color ?? Color.primary).opacity(row.kind == nil ? 0.35 : 0.85))
                    .frame(width: max(2, g.size.width * share))
            }
            .frame(height: 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

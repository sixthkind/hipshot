import AppKit
import SwiftUI

// Design tokens for the "Glass" redesign (design/README.md). Chat Style choices
// persist via @AppStorage; everything reads them through these helpers so the
// panel and the Settings preview stay in sync.

/// Removed 2026-07-22: `quietGray`. With a free accent picker it was just
/// "accent fill with a gray accent", and a stored "quietGray" decodes through
/// the `?? .accentTint` fallback every call site already had — that IS the
/// migration.
enum BubbleStyle: String, CaseIterable, Identifiable {
    case accentTint
    case accentFill

    var id: String { rawValue }
    var label: String {
        switch self {
        case .accentTint: "Accent tint"
        case .accentFill: "Accent fill"
        }
    }
}

enum StreamingMode: String, CaseIterable, Identifiable {
    case perCharacter
    /// Delta 4 renamed "By chunk" → "Per-sentence" (mirroring raw snapshots
    /// mid-word read as the same stutter as per-character did). The RAW VALUE
    /// deliberately stays "byChunk" so saved prefs migrate silently — this is
    /// the whole migration; there is no other decode path.
    case perSentence = "byChunk"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .perCharacter: "Per-character"
        case .perSentence: "Per-sentence"
        }
    }
}

/// Settings whose first-run value is decided in one place, so the Settings
/// toggle, the chat view and the panel controller cannot disagree before the
/// user has chosen. A saved choice always wins.
enum AppDefaults {
    static let terminalEnabledKey = "terminalEnabled"
    static let terminalEnabledDefault = true

    static var terminalEnabled: Bool {
        UserDefaults.standard.object(forKey: terminalEnabledKey) as? Bool ?? terminalEnabledDefault
    }

    /// Settings › General › Panel: hide the panel when you switch desktops
    /// (a swipe, ⌃←/⌃→, Mission Control). Off keeps it up across the switch.
    /// A pinned panel always stays.
    static let closeOnDesktopChangeKey = "closeOnDesktopChange"
    static let closeOnDesktopChangeDefault = true

    static var closeOnDesktopChange: Bool {
        UserDefaults.standard.object(forKey: closeOnDesktopChangeKey) == nil
            ? closeOnDesktopChangeDefault
            : UserDefaults.standard.bool(forKey: closeOnDesktopChangeKey)
    }

    /// Settings › General › Panel: blur the rest of the panel's display while
    /// it is open, pinned or not (BackdropBlur).
    static let blurBackgroundKey = "blurBackground"
    static let blurBackgroundDefault = false

    static var blurBackground: Bool {
        UserDefaults.standard.object(forKey: blurBackgroundKey) as? Bool ?? blurBackgroundDefault
    }
}

/// The text sizes ⌘+ / ⌘− step: one for the chat (transcript and composer), one
/// for terminals. Kept apart because they are read differently: a terminal at a
/// comfortable size is no sign the chat should change too.
enum TextSize {
    /// The chat's sizes: the notches of Settings › General › Text size, which
    /// ⌘+ / ⌘− step through as well, so the slider always sits on one.
    static let chatSizes: [Double] = [11, 13, 15, 17, 20, 24]
    /// Terminals go point by point: their column count follows the size.
    static let terminalRange: ClosedRange<Double> = 9...24

    static let chatKey = "chatFontSize"
    static let chatDefault = 13.0
    static let terminalKey = "terminalFontSize"
    static let terminalDefault = 12.0

    static var terminal: Double {
        let size = UserDefaults.standard.double(forKey: terminalKey)
        return size > 0 ? min(max(size, terminalRange.lowerBound), terminalRange.upperBound) : terminalDefault
    }

    /// The notch nearest a stored size.
    static func chatNotch(_ size: Double) -> Int {
        chatSizes.indices.min { abs(chatSizes[$0] - size) < abs(chatSizes[$1] - size) } ?? 0
    }

    /// Every chat font is its designed size times this, so captions, code and
    /// headings keep their proportions to the body text.
    static func chatScale(_ size: Double) -> CGFloat {
        CGFloat(chatSizes[chatNotch(size)] / chatDefault)
    }

    static func stepChat(by delta: Int) {
        let stored = UserDefaults.standard.double(forKey: chatKey)
        let next = chatNotch(stored > 0 ? stored : chatDefault) + delta
        guard chatSizes.indices.contains(next) else { return }
        UserDefaults.standard.set(chatSizes[next], forKey: chatKey)
    }

    static func stepTerminal(by delta: Int) {
        let next = terminal + Double(delta)
        guard terminalRange.contains(next) else { return }
        UserDefaults.standard.set(next, forKey: terminalKey)
        TerminalSessionStore.shared.applyFontSize()
    }
}

private struct ChatScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// `TextSize.chatScale`, set once by ChatView. An environment value rather
    /// than a parameter: it reaches rows through their Equatable gate.
    var chatScale: CGFloat {
        get { self[ChatScaleKey.self] }
        set { self[ChatScaleKey.self] = newValue }
    }
}

/// How long the panel must stay closed before the next open starts a new chat
/// (Settings › General › New Chat). The raw value is seconds: 0 = every open,
/// -1 = never, so the stored preference is a plain Int.
enum NewChatTimeout: Int, CaseIterable, Identifiable {
    case everyTime = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case tenMinutes = 600
    case thirtyMinutes = 1800
    case oneHour = 3600
    case twoHours = 7200
    case sixHours = 21600
    case never = -1

    static let key = "newChatAfter"
    static let defaultValue = NewChatTimeout.fiveMinutes.rawValue

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .everyTime: "Every time"
        case .oneMinute: "1 minute"
        case .fiveMinutes: "5 minutes"
        case .tenMinutes: "10 minutes"
        case .thirtyMinutes: "30 minutes"
        case .oneHour: "1 hour"
        case .twoHours: "2 hours"
        case .sixHours: "6 hours"
        case .never: "Never"
        }
    }

    /// Whether a panel closed for this many seconds should open on a new chat.
    func isExpired(closedFor seconds: TimeInterval) -> Bool {
        switch self {
        case .never: false
        case .everyTime: true
        default: seconds >= Double(rawValue)
        }
    }

    /// The saved choice; a missing or unknown value means the 5-minute default.
    static var current: NewChatTimeout {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil,
              let value = NewChatTimeout(rawValue: defaults.integer(forKey: key)) else {
            return NewChatTimeout(rawValue: defaultValue) ?? .fiveMinutes
        }
        return value
    }
}

/// App-wide appearance override (Settings › General › Chat Style). Applied via
/// NSApp.appearance so every window flips together — panel, Settings, popovers;
/// .preferredColorScheme alone would not reach the NSPanel chrome. `auto` (nil)
/// tracks the system live, no relaunch.
enum AppearanceChoice: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Auto"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .auto: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    static func applyCurrent() {
        let raw = UserDefaults.standard.string(forKey: "appearance") ?? AppearanceChoice.auto.rawValue
        NSApp.appearance = (AppearanceChoice(rawValue: raw) ?? .auto).nsAppearance
    }
}

enum Theme {
    /// The four preset accent choices; Settings adds a color well beside them
    /// for a custom hex (stored separately under "customAccentColor" so the
    /// swatch survives switching to a preset and back).
    static let accentOptions = ["#0A84FF", "#BF5AF2", "#FF9F0A", "#30D158"]
    static let defaultAccentHex = "#0A84FF"

    static let warningOrange = color("#FF9F0A")
    static let stopRed = color("#FF453A")
    /// Warning text needs a darker tone on light backgrounds to stay readable.
    static let warningTextLight = color("#C93400")

    static var currentAccent: Color {
        color(UserDefaults.standard.string(forKey: "accentColor") ?? defaultAccentHex)
    }

    static func color(_ hex: String) -> Color {
        Color(nsColor: nsColor(hex))
    }

    static func nsColor(_ hex: String) -> NSColor {
        let (red, green, blue) = components(hex)
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    /// Parsed sRGB components, 0…1. Anything that isn't exactly six hex digits
    /// falls back to the default accent rather than to black — a stored value
    /// this can't read is a bug to be visible in Settings, not a black panel.
    static func components(_ hex: String) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        func parse(_ text: String) -> (CGFloat, CGFloat, CGFloat)? {
            let cleaned = text.hasPrefix("#") ? String(text.dropFirst()) : text
            guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
            return (
                CGFloat((value >> 16) & 0xFF) / 255,
                CGFloat((value >> 8) & 0xFF) / 255,
                CGFloat(value & 0xFF) / 255
            )
        }
        return parse(hex) ?? parse(defaultAccentHex) ?? (0, 0, 0)
    }

    // sRGB HSB ⇄ hex. The custom-accent picker works in HSB and stores hex, so
    // both directions live here and are exact inverses at 8-bit precision.
    // Deliberately hand-rolled rather than going through NSColor/Color: the
    // system color panel hands back EXTENDED-range (HDR) colors whose
    // components exceed 1, and packing those into a hex saturates every
    // channel — that was the "my custom accent turns white" bug (2026-07-22).
    // Nothing here can leave 0…1.

    static func hex(hue: Double, saturation: Double, brightness: Double) -> String {
        let (red, green, blue) = rgb(hue: hue, saturation: saturation, brightness: brightness)
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    static func hsb(_ hex: String) -> (hue: Double, saturation: Double, brightness: Double) {
        let (red, green, blue) = components(hex)
        let high = max(red, green, blue), low = min(red, green, blue)
        let delta = high - low
        var hue: CGFloat = 0
        if delta > 0 {
            switch high {
            case red: hue = (green - blue) / delta + (green < blue ? 6 : 0)
            case green: hue = (blue - red) / delta + 2
            default: hue = (red - green) / delta + 4
            }
            hue /= 6
        }
        return (Double(hue), Double(high > 0 ? delta / high : 0), Double(high))
    }

    private static func rgb(hue: Double, saturation: Double, brightness: Double) -> (Double, Double, Double) {
        let wrapped = (hue.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * 6
        let saturation = min(max(saturation, 0), 1)
        let value = min(max(brightness, 0), 1)
        let sector = floor(wrapped)
        let fraction = wrapped - sector
        let p = value * (1 - saturation)
        let q = value * (1 - saturation * fraction)
        let t = value * (1 - saturation * (1 - fraction))
        switch Int(sector) % 6 {
        case 0: return (value, t, p)
        case 1: return (q, value, p)
        case 2: return (p, value, t)
        case 3: return (p, q, value)
        case 4: return (t, p, value)
        default: return (value, p, q)
        }
    }

    private static func byte(_ value: Double) -> Int {
        Int((min(max(value, 0), 1) * 255).rounded())
    }

    /// Black or white text for a fill of this color. A free accent picker means
    /// an "Accent fill" bubble can now be pale yellow, where fixed white text
    /// was unreadable.
    ///
    /// The split is CIE L* (perceptual lightness) at 60, NOT "whichever wins the
    /// WCAG contrast ratio": maximizing the ratio puts BLACK text on system blue
    /// (#0A84FF scores 5.7 against black vs 3.7 against white), which no design
    /// system — Apple's included — actually does. L* ≥ 60 is the light/dark
    /// split that matches how a filled bubble reads.
    static func contrastingNSColor(on hex: String) -> NSColor {
        let (red, green, blue) = components(hex)
        func linear(_ channel: CGFloat) -> Double {
            let c = Double(channel)
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        let lightness = luminance <= 0.008856 ? 903.3 * luminance : 116 * pow(luminance, 1.0 / 3) - 16
        return lightness >= 60 ? .black : .white
    }

    static func contrastingForeground(on hex: String) -> Color {
        Color(nsColor: contrastingNSColor(on: hex))
    }

    // Bubble styles — tint = accent at 19% (dark) / 15% (light), fill = accent.
    static func bubbleFill(style: BubbleStyle, accentHex: String, dark: Bool) -> Color {
        let accent = color(accentHex)
        switch style {
        case .accentTint: return accent.opacity(dark ? 0.19 : 0.15)
        case .accentFill: return accent
        }
    }

    /// Tinted bubbles are mostly panel, so text stays `.primary`; a filled
    /// bubble takes whichever of black/white the accent can carry.
    static func bubbleForeground(style: BubbleStyle, accentHex: String) -> Color {
        style == .accentFill ? contrastingForeground(on: accentHex) : .primary
    }

    static func bubbleForegroundNSColor(style: BubbleStyle, accentHex: String) -> NSColor {
        style == .accentFill ? contrastingNSColor(on: accentHex) : .labelColor
    }

    static func panelBorder(dark: Bool) -> Color {
        Color.white.opacity(dark ? 0.16 : 0.65)
    }

    // Semantic surfaces (delta 2): the transcript uses three depth levels that
    // must keep their relationships in both modes — chat text sits flat on
    // glass, code blocks RECESS, pasteable blocks LIFT.

    /// Lifted surface — pasteable blocks: light fill + hairline, "take this".
    static func liftedFill(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }

    static func liftedBorder(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    static func liftedDivider(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    /// Recessed surface — code blocks.
    static func recessedFill(dark: Bool) -> Color {
        dark ? Color.black.opacity(0.35) : Color.black.opacity(0.05)
    }

    static func recessedHeader(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.04) : Color.black.opacity(0.03)
    }

    static func recessedBorder(dark: Bool) -> Color {
        dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    static func recessedCaption(dark: Bool) -> Color {
        dark ? color("#DFDFE6").opacity(0.5) : color("#3C3C43").opacity(0.6)
    }
}

// MARK: - Glass materials

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

/// The panel's backdrop. Liquid glass (behind-window blur + glassEffect where the
/// OS supports it) with an optional user-tint fill; or a solid opaque fill when
/// the Liquid glass toggle is off — or Reduce Transparency is on, which always
/// wins. `panelTint` of -1 means "follow the system glass appearance"; 0–1 maps
/// to a fill opacity layered behind the blur.
struct PanelGlassBackground: View {
    @AppStorage("liquidGlass") private var liquidGlass = true
    @AppStorage("panelTint") private var panelTint = -1.0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if !liquidGlass || reduceTransparency {
            solidFill
        } else {
            ZStack {
                if #available(macOS 26.0, *) {
                    // glassEffect alone — a second live NSVisualEffectView backdrop
                    // underneath doubled the compositing cost for no visual gain.
                    // If glass ever stops sampling behind the window (blank/clear
                    // panel), re-add VisualEffectBackground() beneath it.
                    // Untouched slider (-1) keeps the system `regular` look; once
                    // set, the `clear` variant + a 0→max tint ramp spans genuinely
                    // transparent → strongly tinted (`regular`'s inherent frosting
                    // put a floor under how clear the panel could get).
                    if panelTint >= 0 {
                        Color.clear.glassEffect(.clear, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    } else {
                        Color.clear.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    }
                } else {
                    VisualEffectBackground()
                    if panelTint < 0 {
                        // Pre-glass fallback default tint.
                        scheme == .dark
                            ? Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255).opacity(0.55)
                            : Color(red: 250 / 255, green: 250 / 255, blue: 252 / 255).opacity(0.62)
                    }
                }
                if panelTint >= 0 {
                    tintFill(min(panelTint, 1))
                }
            }
        }
    }

    private var solidFill: Color {
        scheme == .dark ? Theme.color("#232326") : Theme.color("#f5f5f7")
    }

    // Linear from zero — the delta spec's 0.30/0.40 floor meant the "Clear" end
    // of the slider was never actually clear. Ceiling 0.95: "Tinted" reads as
    // near-solid (the old 0.80/0.85 still looked quite transparent) while
    // keeping a whisper of glass; fully solid remains the Liquid glass toggle.
    private func tintFill(_ t: Double) -> Color {
        scheme == .dark
            ? Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255).opacity(0.95 * t)
            : Color(red: 250 / 255, green: 250 / 255, blue: 252 / 255).opacity(0.95 * t)
    }
}

/// Blur behind the floating header pills, matching the frosted backdrop of the
/// model/history popovers. `.withinWindow` is the important part: it samples
/// and blurs the transcript scrolling underneath the pill, not just whatever is
/// behind the whole panel window. Hit-testing returns nil so clicks still reach
/// the buttons sitting on top.
struct PillBlurBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = PassthroughVisualEffectView()
        view.material = material
        view.blendingMode = .withinWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

private final class PassthroughVisualEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Header chrome pills: capsule, hairline stroke, brighter on hover, brighter
/// still while the control it opens is showing (7c's pressed state). The
/// backdrop is a popover-strength within-window blur plus a near-opaque tint so
/// scrolled transcript text cannot clutter the header; Reduce Transparency
/// falls back to a solid fill.
struct PillBackground: ViewModifier {
    var hovered = false
    var pressed = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let solidFill: Color = dark ? Theme.color("#2C2C2E") : Theme.color("#F5F5F7")
        let tint: Color = dark
            ? Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)
                .opacity(pressed ? 0.92 : hovered ? 0.88 : 0.84)
            : Color(red: 250 / 255, green: 250 / 255, blue: 252 / 255)
                .opacity(pressed ? 0.95 : hovered ? 0.92 : 0.88)
        let stroke: Color = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
        content
            .background {
                ZStack {
                    if reduceTransparency {
                        solidFill
                    } else {
                        PillBlurBackground(material: .popover)
                        tint
                    }
                }
                .clipShape(Capsule())
            }
            .overlay(Capsule().strokeBorder(stroke, lineWidth: 0.5))
    }
}

/// Floating glass layer used by the input capsule and the cards above it.
struct GlassCard<S: InsettableShape>: ViewModifier {
    var shape: S
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let fill: Color = scheme == .dark ? Color.white.opacity(0.09) : Color.white.opacity(0.75)
        let stroke: Color = scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
        content
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(stroke, lineWidth: 0.5))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 12, y: 8)
    }
}

extension View {
    func pillBackground(hovered: Bool = false, pressed: Bool = false) -> some View {
        modifier(PillBackground(hovered: hovered, pressed: pressed))
    }

    func glassCard<S: InsettableShape>(_ shape: S) -> some View {
        modifier(GlassCard(shape: shape))
    }
}

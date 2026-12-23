import AppKit
import SwiftUI

/// How the chat panel presents itself (Settings › Appearance › Panel style).
/// `.floating` is the classic glass window; `.notch` drops a black panel out
/// of the MacBook notch (or the top-center of a notchless screen). Only the
/// window's shape, placement and show/hide motion differ — the chat is the
/// same view either way.
enum PanelStyle: String, CaseIterable, Identifiable {
    case floating, notch

    static let key = "panelStyle"

    /// What a fresh install uses. A saved choice always wins.
    static let defaultStyle = PanelStyle.notch

    static var current: PanelStyle {
        PanelStyle(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? defaultStyle
    }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .floating: "Floating window"
        case .notch: "Notch"
        }
    }
}

/// Where the notch panel attaches on one screen, in global (Cocoa) coordinates.
struct NotchAnchor {
    /// The camera housing (or its stand-in): top edge flush with the screen top.
    var rect: CGRect
    /// True for a real camera housing; false for the stand-in used on screens
    /// without a notch.
    var isPhysical = true
    /// Height of the band at the panel's top, level with the camera: no chat
    /// content draws there, only the header pills beside the notch. At least
    /// 30pt so a pill fits even under a notchless screen's ~24pt menu bar.
    var topInset: CGFloat { max(rect.height, 30) }

    /// Fallback width for screens without a notch, close to a real housing.
    private static let standInWidth: CGFloat = 180

    static func anchor(on screen: NSScreen) -> NotchAnchor {
        let frame = screen.frame
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            // These areas may come in screen-local or global x; normalize so a
            // notched display that is not the leftmost one still lines up.
            func global(_ x: CGFloat) -> CGFloat {
                x >= frame.minX && x <= frame.maxX ? x : frame.minX + x
            }
            let minX = global(left.maxX)
            let maxX = global(right.minX)
            let height = screen.safeAreaInsets.top
            if maxX > minX {
                return NotchAnchor(rect: CGRect(x: minX, y: frame.maxY - height, width: maxX - minX, height: height))
            }
        }
        // No notch: the menu bar's height (the visible frame stops below it)
        // at the top-center stands in for the housing.
        let menuBar = max(frame.maxY - screen.visibleFrame.maxY, 24)
        return NotchAnchor(rect: CGRect(
            x: frame.midX - standInWidth / 2,
            y: frame.maxY - menuBar,
            width: standInWidth,
            height: menuBar
        ), isPhysical: false)
    }
}

/// The island outline: flat top flush with the screen edge, concave
/// "shoulders" flaring into the menu bar at both top corners, rounded bottom
/// corners. Built from one fixed sequence of segments so Core Animation can
/// interpolate between a notch-sized and a full-sized outline.
enum NotchOutline {
    /// Shoulder flare of the open panel; its content is inset by this much
    /// on each side so nothing draws in the flare.
    static let shoulder: CGFloat = 10
    static let bottomRadius: CGFloat = 22

    /// `body` is the main rectangle below the screen top; the shoulders reach
    /// `shoulder` beyond its left and right edges. Top-left origin (y down).
    static func path(body: CGRect, shoulder: CGFloat, radius: CGFloat) -> CGPath {
        let s = max(0, min(shoulder, body.height / 2))
        let r = max(0, min(radius, body.width / 2, body.height - s))
        let top = body.minY, bottom = body.maxY
        let left = body.minX, right = body.maxX
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left - s, y: top))
        path.addQuadCurve(to: CGPoint(x: left, y: top + s), control: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: left, y: bottom - r))
        path.addQuadCurve(to: CGPoint(x: left + r, y: bottom), control: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: right - r, y: bottom))
        path.addQuadCurve(to: CGPoint(x: right, y: bottom - r), control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: top + s))
        path.addQuadCurve(to: CGPoint(x: right + s, y: top), control: CGPoint(x: right, y: top))
        path.closeSubpath()
        return path
    }

    /// The open panel's outline filling `size`.
    static func open(in size: CGSize) -> CGPath {
        path(
            body: CGRect(x: shoulder, y: 0, width: max(0, size.width - shoulder * 2), height: size.height),
            shoulder: shoulder,
            radius: bottomRadius
        )
    }

    /// The outline shrunk to the notch, for a panel of `size` whose top-center
    /// sits on the notch's top-center.
    static func closed(in size: CGSize, notch: CGSize) -> CGPath {
        path(
            body: CGRect(x: (size.width - notch.width) / 2, y: 0, width: notch.width, height: notch.height),
            shoulder: 4,
            radius: min(10, notch.height / 3)
        )
    }
}

extension NotchOutline {
    /// One animation frame's outline: a body of `frame.size` hanging from the
    /// top edge, centered on `midX`. Its shoulders and corners morph from the
    /// notch's (`frame.shape` 0) to the open panel's (1).
    ///
    /// `leftExtra` / `rightExtra` widen the body to either side: the closed
    /// state that keeps the activity indicator's wings beside the notch.
    static func island(
        midX: CGFloat, frame: IslandMotion.Frame, notchHeight: CGFloat,
        leftExtra: CGFloat = 0, rightExtra: CGFloat = 0
    ) -> CGPath {
        let t = frame.shape
        let closedRadius = min(10, notchHeight / 3)
        return path(
            body: CGRect(
                x: midX - frame.size.width / 2 - leftExtra, y: 0,
                width: frame.size.width + leftExtra + rightExtra, height: frame.size.height
            ),
            shoulder: 4 + (shoulder - 4) * t,
            radius: closedRadius + (bottomRadius - closedRadius) * t
        )
    }
}

/// SwiftUI form of the open outline, for the panel's fill and clip.
struct NotchPanelShape: Shape {
    func path(in rect: CGRect) -> Path {
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        let outline = NotchOutline.open(in: rect.size)
        return Path(outline.copy(using: &transform) ?? outline)
    }
}

/// The panel's clip: the notch island, or the floating window's rounded rect.
struct PanelOutline: Shape {
    var notch: Bool

    func path(in rect: CGRect) -> Path {
        notch
            ? NotchPanelShape().path(in: rect)
            : RoundedRectangle(cornerRadius: 24, style: .continuous).path(in: rect)
    }
}

/// The island's open/close motion. Width and height each ride their own
/// spring: opening, the height leads and both swing a little past full size
/// before settling; closing, both ease in without any swing, the height
/// pulling up ahead of the narrowing. The frames are computed once and
/// played by Core Animation as keyframes, so nothing runs per frame here.
enum IslandMotion {
    /// A damped spring's step response, parameterized by perceived duration
    /// and bounce (0 = no overshoot).
    struct Spring {
        var duration: Double
        var bounce: Double

        /// Progress 0 → 1 (passing 1 when it bounces) at `t` seconds.
        func progress(_ t: Double) -> Double {
            guard t > 0 else { return 0 }
            let omega = 2 * Double.pi / duration
            let zeta = 1 - bounce
            if zeta >= 1 {
                return 1 - exp(-omega * t) * (1 + omega * t)
            }
            let damped = omega * (1 - zeta * zeta).squareRoot()
            return 1 - exp(-zeta * omega * t)
                * (cos(damped * t) + zeta * omega / damped * sin(damped * t))
        }
    }

    static let openHeight = Spring(duration: 0.36, bounce: 0.2)
    static let openWidth = Spring(duration: 0.42, bounce: 0.22)
    static let closeHeight = Spring(duration: 0.24, bounce: 0)
    static let closeWidth = Spring(duration: 0.28, bounce: 0)
    /// The farthest the island may swing past its open size, in points. The
    /// window keeps this much transparent margin so the swing has room.
    static let overshootLimit: CGFloat = 12

    /// One sampled frame: the island's body size and how far through the
    /// motion (0 = notch, 1 = open) its corners are.
    struct Frame {
        var size: CGSize
        var shape: CGFloat
    }

    /// Frames from `from` to `to` at 120 per second, ending exactly at `to`,
    /// plus the motion's duration. `opening` picks the springs. A close that
    /// starts part-way through an open passes that point's corner progress as
    /// `startShape`, so the corners continue from where they were.
    static func frames(from: CGSize, to: CGSize, opening: Bool, startShape: CGFloat = 1) -> (frames: [Frame], duration: Double) {
        let widthSpring = opening ? openWidth : closeWidth
        let heightSpring = opening ? openHeight : closeHeight
        func side(_ a: CGFloat, _ b: CGFloat, _ spring: Spring, _ t: Double) -> CGFloat {
            let value = a + (b - a) * CGFloat(spring.progress(t))
            // Cap the swing past the larger end; never shrink below zero.
            return min(max(value, 0), max(a, b) + overshootLimit)
        }
        let step = 1.0 / 120
        var samples: [(t: Double, frame: Frame)] = []
        var settled = step
        var t = 0.0
        while t <= 1.2 {
            let size = CGSize(width: side(from.width, to.width, widthSpring, t),
                              height: side(from.height, to.height, heightSpring, t))
            let shape = CGFloat(min(1, max(0, heightSpring.progress(t))))
            samples.append((t, Frame(size: size, shape: opening ? shape : startShape * (1 - shape))))
            if abs(size.width - to.width) > 0.5 || abs(size.height - to.height) > 0.5 { settled = t + step }
            t += step
        }
        let kept = samples.filter { $0.t < settled }.map(\.frame)
            + [Frame(size: to, shape: opening ? 1 : 0)]
        return (kept, max(settled, step))
    }
}

// MARK: - Island styling

private struct IslandStyleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while the chat is drawn as the notch island (black, flat): chrome
    /// that is a floating glass card in the window style drops its backing.
    var islandStyle: Bool {
        get { self[IslandStyleKey.self] }
        set { self[IslandStyleKey.self] = newValue }
    }
}

/// `glassCard` in the window style, nothing in the island: the input sits
/// straight on the black panel, with no fill, border or shadow.
struct IslandAwareGlassCard<S: InsettableShape>: ViewModifier {
    var shape: S
    @Environment(\.islandStyle) private var island

    func body(content: Content) -> some View {
        if island { content } else { content.glassCard(shape) }
    }
}

extension View {
    func islandAwareGlassCard<S: InsettableShape>(_ shape: S) -> some View {
        modifier(IslandAwareGlassCard(shape: shape))
    }
}

/// `pillBackground` when `enabled`, otherwise the bare content.
struct OptionalPillBackground: ViewModifier {
    var enabled: Bool
    var hovered: Bool
    var pressed: Bool

    func body(content: Content) -> some View {
        if enabled { content.pillBackground(hovered: hovered, pressed: pressed) } else { content }
    }
}

// MARK: - Resize grip

/// The notch island's resize grip: a thin invisible strip along the inside
/// of the island's visible bottom edge. The window's own edge sits lower (the
/// transparent margin the open spring swings into), so the notch style
/// resizes from here instead. Reports drag distances; the controller decides
/// the height.
final class NotchResizeHandle: NSView {
    static let thickness: CGFloat = 6

    var onBegin: (() -> Void)?
    /// Points the pointer has moved DOWN since the drag began.
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?

    private var startY: CGFloat = 0
    private var dragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Flipped container: a flexible TOP margin keeps the grip at a fixed
        // distance from the bottom as the panel's height changes.
        autoresizingMask = [.width, .minYMargin]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeUpDown.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.resizeUpDown.set() }
    override func mouseExited(with event: NSEvent) {
        if !dragging { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        startY = NSEvent.mouseLocation.y
        onBegin?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        // Screen coordinates are y-up: moving down lowers y.
        onDrag?(startY - NSEvent.mouseLocation.y)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        onEnd?()
        if !NSMouseInRect(convert(event.locationInWindow, from: nil), bounds, isFlipped) {
            NSCursor.arrow.set()
        }
    }
}

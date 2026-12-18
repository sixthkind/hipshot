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

    static var current: PanelStyle {
        PanelStyle(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .floating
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
    /// Height of the strip the panel keeps empty at its top so nothing draws
    /// behind the camera or across the menu bar.
    var topInset: CGFloat { rect.height }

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
        ))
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

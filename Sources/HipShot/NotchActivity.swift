import AppKit
import QuartzCore

/// The notch style's "still working" indicator. When the panel is closed while
/// a reply is still streaming, a small black extension grows out of the notch
/// to its left, shaped like the notch itself, with the thinking dot pulsing in
/// it. When the reply finishes it draws back into the notch.
///
/// A window of its own at the island's level, click-through, with the motion
/// worked out once and played by Core Animation: nothing runs per frame here,
/// and the dot's pulse is a render-server animation that is removed when the
/// window goes away. Only drawn next to a physical notch — a notchless screen
/// has no housing for it to extend from.
@MainActor
final class NotchActivityIndicator {
    /// How far the extension reaches left of the notch.
    static let extensionWidth: CGFloat = 30
    /// Transparent room left of the extension for the shoulder flare and the
    /// opening swing.
    private static let pad: CGFloat = 10
    /// Same shoulder and corner as the notch outline's closed state.
    private static let shoulder: CGFloat = 4
    private static let dotSize: CGFloat = 7

    private var window: NSPanel?
    private let shape = CAShapeLayer()
    private let dotHost = CALayer()
    private let dot = CALayer()
    private(set) var isShown = false
    private var isRetracting = false
    /// Invalidates the completion of an animation that was superseded.
    private var generation = 0
    private var height: CGFloat = 32
    private var width: CGFloat = 0

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init() {
        shape.fillColor = NSColor.black.cgColor
        shape.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
        dotHost.actions = ["opacity": NSNull(), "position": NSNull(), "bounds": NSNull()]
        dot.actions = ["opacity": NSNull(), "position": NSNull(), "bounds": NSNull()]
        dot.cornerRadius = Self.dotSize / 2
        dot.bounds = CGRect(x: 0, y: 0, width: Self.dotSize, height: Self.dotSize)
        dotHost.addSublayer(dot)
    }

    // MARK: - Show / hide

    /// Grows the extension out of the notch described by `anchor`. A no-op
    /// while it is already out; if it was drawing back in, it springs out again.
    ///
    /// `animated: false` places it fully out at once, for when the closing
    /// panel has just collapsed into this very shape.
    func show(anchor: NotchAnchor, animated: Bool = true) {
        guard anchor.isPhysical else { return }
        if isShown, !isRetracting { return }
        let revive = isShown
        generation += 1
        let gen = generation
        isRetracting = false

        let extent = Self.extensionWidth
        height = anchor.rect.height
        width = Self.pad + extent + anchor.rect.width / 2
        let frame = NSRect(
            x: anchor.rect.minX - extent - Self.pad, y: anchor.rect.minY,
            width: width, height: height
        )
        let window = window ?? makeWindow(frame: frame)
        window.setFrame(frame, display: false)
        self.window = window
        guard let container = window.contentView, let layer = container.layer else { return }
        layoutLayers(in: layer, bounds: container.bounds)
        shape.removeAllAnimations()
        dotHost.removeAllAnimations()
        shape.path = path(bodyWidth: extent, in: layer)
        isShown = true

        // The dot: the thinking indicator's — accent, 7pt, fading to 25%.
        dot.backgroundColor = Theme.nsColor(
            UserDefaults.standard.string(forKey: "accentColor") ?? Theme.defaultAccentHex
        ).cgColor
        startPulse()

        if revive {
            dotHost.opacity = 1
            window.alphaValue = 1
            window.orderFrontRegardless()
            return
        }
        if !animated {
            window.alphaValue = 1
            window.orderFrontRegardless()
            dotHost.opacity = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.2
            fade.fillMode = .backwards
            dotHost.add(fade, forKey: "fadeIn")
            return
        }
        if reduceMotion {
            dotHost.opacity = 1
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                window.animator().alphaValue = 1
            }
            return
        }
        window.alphaValue = 1
        window.orderFrontRegardless()
        play(
            widths: Self.widths(spring: Spring(duration: 0.38, bounce: 0.22), from: 0, to: extent, overshoot: 4),
            in: layer, gen: gen, completion: {}
        )
        dotHost.opacity = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        fade.beginTime = CACurrentMediaTime() + 0.12
        fade.fillMode = .backwards
        dotHost.add(fade, forKey: "fadeIn")
    }

    /// Draws the extension back into the notch (or removes it at once).
    func hide(animated: Bool) {
        guard isShown, let window, let layer = window.contentView?.layer else { return }
        generation += 1
        let gen = generation
        let finish: () -> Void = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.window?.orderOut(nil)
            self.window?.alphaValue = 1
            self.shape.removeAllAnimations()
            self.dotHost.removeAllAnimations()
            self.dot.removeAllAnimations()
            self.isShown = false
            self.isRetracting = false
        }
        guard animated else {
            finish()
            return
        }
        isRetracting = true
        if reduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                window.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated(finish) })
            return
        }
        let extent = Self.extensionWidth
        play(
            widths: Self.widths(spring: Spring(duration: 0.28, bounce: 0), from: extent, to: 0, overshoot: 0),
            in: layer, gen: gen, completion: finish
        )
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.1
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        dotHost.add(fade, forKey: "fadeOut")
    }

    // MARK: - Pieces

    private func makeWindow(frame: NSRect) -> NSPanel {
        let panel = NotchActivityWindow(contentRect: frame)
        let container = PanelContainerView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.addSublayer(shape)
        container.layer?.addSublayer(dotHost)
        panel.contentView = container
        OverlaySpace.shared?.add(panel)
        return panel
    }

    private func layoutLayers(in layer: CALayer, bounds: CGRect) {
        shape.frame = bounds
        dotHost.frame = bounds
        // The dot sits in the middle of the extension (flipped container:
        // top-down coordinates, so the vertical middle is height / 2).
        dot.position = CGPoint(x: Self.pad + Self.extensionWidth / 2, y: height / 2)
    }

    /// The pulse of the thinking indicator: full to 25% and back, 0.8s each way.
    private func startPulse() {
        dot.removeAnimation(forKey: "pulse")
        guard !reduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.25
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.add(pulse, forKey: "pulse")
    }

    // MARK: - Shape and motion

    /// The extension's outline with a body `bodyWidth` wide, its right edge
    /// fixed in the notch's middle: a flat top, a shoulder flaring into the
    /// menu bar at the top left, and a rounded bottom left — the notch's own
    /// closed-state corners. Where the body reaches the housing it is hidden
    /// behind the hardware.
    private func path(bodyWidth: CGFloat, in layer: CALayer) -> CGPath {
        let right = width
        let left = Self.pad + Self.extensionWidth - bodyWidth
        let grown = Self.extensionWidth > 0 ? min(1, max(0, bodyWidth / Self.extensionWidth)) : 0
        let flare = Self.shoulder * grown
        let radius = max(0, min(10, height / 3, bodyWidth))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left - flare, y: 0))
        path.addQuadCurve(to: CGPoint(x: left, y: flare), control: CGPoint(x: left, y: 0))
        path.addLine(to: CGPoint(x: left, y: height - radius))
        path.addQuadCurve(to: CGPoint(x: left + radius, y: height), control: CGPoint(x: left, y: height))
        path.addLine(to: CGPoint(x: right, y: height))
        path.addLine(to: CGPoint(x: right, y: 0))
        path.closeSubpath()
        // Same orientation rule as the panel's island: flip when the layer is y-up.
        guard !layer.contentsAreFlipped() else { return path }
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: layer.bounds.height)
        return path.copy(using: &flip) ?? path
    }

    /// Plays the body widths as keyframes; `completion` runs when they end,
    /// unless a newer animation superseded this one.
    private func play(widths: [CGFloat], in layer: CALayer, gen: Int, completion: @escaping () -> Void) {
        let animation = CAKeyframeAnimation(keyPath: "path")
        animation.values = widths.map { path(bodyWidth: $0, in: layer) }
        animation.duration = Double(widths.count - 1) / 120
        animation.calculationMode = .linear
        shape.path = path(bodyWidth: widths.last ?? 0, in: layer)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard self?.generation == gen else { return }
                completion()
            }
        }
        shape.add(animation, forKey: "grow")
        CATransaction.commit()
    }

    /// A damped spring's step response (see IslandMotion.Spring), sampled at
    /// 120 per second from `from` to `to`, ending exactly on `to`. `overshoot`
    /// caps how far past `to` it may swing, in points.
    private static func widths(spring: Spring, from: CGFloat, to: CGFloat, overshoot: CGFloat) -> [CGFloat] {
        let step = 1.0 / 120
        var samples: [CGFloat] = []
        var settled = 0
        var t = 0.0
        while t <= 1.2 {
            var value = from + (to - from) * CGFloat(spring.progress(t))
            value = to >= from ? min(value, to + overshoot) : max(value, to)
            value = max(0, value)
            samples.append(value)
            if abs(value - to) > 0.3 { settled = samples.count }
            t += step
        }
        return Array(samples.prefix(max(settled, 1))) + [to]
    }

    private typealias Spring = IslandMotion.Spring
}

/// Borderless, non-activating, click-through, above the menu bar.
private final class NotchActivityWindow: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = PanelController.notchLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Borderless windows are not pushed below the menu bar, but be explicit:
    /// the extension's top edge is the screen's.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

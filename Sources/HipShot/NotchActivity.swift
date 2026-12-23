import AppKit
import QuartzCore

/// The notch's "still working" indicator: a black extension of the camera
/// housing, shaped like the notch itself, that shows while something works
/// and the panel is not open at the notch.
///
/// - A HipShot reply still streaming (notch style, panel closed): the left
///   wing holds the pulsing thinking dot, as before.
/// - A coding agent working (Claude Code, Codex, OpenCode — see
///   AgentMonitor): the left wing holds one breathing glyph per harness in its
///   colour, the right wing the time the turn has run (or tokens / cost), in
///   the first harness's colour. Both wings are then the same width.
///
/// A window of its own at the island's level, with the motion worked out
/// once and played by Core Animation: nothing runs per frame here (the only
/// timer is the reading's 1s tick while it shows). Only drawn beside a
/// physical notch. Clicks on the black open the panel (`onClick`);
/// transparent parts of the window let clicks through.
@MainActor
final class NotchActivityIndicator {
    /// The chat dot's wing, as it always was.
    static let extensionWidth: CGFloat = 30
    /// Agent wings: at least / at most this wide.
    private static let minWing: CGFloat = 44
    private static let maxWing: CGFloat = 80
    /// Gap between the housing and the first glyph / the reading.
    static let innerGap: CGFloat = 10
    private static let outerPad: CGFloat = 10
    /// Click monitors while shown. The window itself ignores the mouse, so the
    /// menu bar beside the notch stays clickable through its transparent sides.
    private var clickMonitors: [Any] = []

    /// Transparent room either side for the shoulder flare and the swing.
    private static let pad: CGFloat = 14
    private static let overshoot: CGFloat = 4
    private static let shoulder: CGFloat = 4
    private static let dotSize: CGFloat = 7
    private static let glyphSpacing: CGFloat = 2
    static let readingFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)

    struct Wings: Equatable {
        var left: CGFloat = 0
        var right: CGFloat = 0
        static let zero = Wings()
        var isZero: Bool { left <= 0 && right <= 0 }
    }

    /// Clicked on the black: the controller opens the panel.
    var onClick: ((_ agents: Bool) -> Void)?

    private var window: NSPanel?
    private let shape = CAShapeLayer()
    private let contentHost = CALayer()
    private let dot = CALayer()
    private let text = CATextLayer()
    private var glyphLayers: [CALayer] = []

    private(set) var isShown = false
    private var isRetracting = false
    /// Invalidates the completion of an animation that was superseded.
    private var generation = 0
    private var anchor: NotchAnchor?
    /// The wings the shape has now (or is animating to).
    private(set) var wings = Wings.zero
    private var chat = false
    private var live: [AgentLiveTurn] = []
    private var shownKinds: [AgentKind] = []
    private var readingShape = ""
    private var tick: Timer?

    /// Smoke harness: no window, no timer, no click monitors, no motion —
    /// the layers live in `offscreenHost` and every update lands at once.
    private let offscreen: Bool
    private var offscreenHost: CALayer?
    private var rootLayer: CALayer? { offscreen ? offscreenHost : window?.contentView?.layer }

    private var reduceMotion: Bool { offscreen || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(offscreen: Bool = false) {
        self.offscreen = offscreen
        shape.fillColor = NSColor.black.cgColor
        for layer in [shape, contentHost, dot, text] as [CALayer] {
            layer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull(),
                             "contents": NSNull(), "string": NSNull(), "foregroundColor": NSNull(), "frame": NSNull()]
        }
        dot.cornerRadius = Self.dotSize / 2
        dot.bounds = CGRect(x: 0, y: 0, width: Self.dotSize, height: Self.dotSize)
        text.font = Self.readingFont
        text.fontSize = Self.readingFont.pointSize
        text.alignmentMode = .left
        text.truncationMode = .none
        contentHost.addSublayer(dot)
        contentHost.addSublayer(text)
    }

    // MARK: - Sizes

    /// The wings for this content (zero when there is nothing to show).
    static func wings(chat: Bool, live: [AgentLiveTurn]) -> Wings {
        let kinds = Array(Set(live.map(\.kind))).sorted()
        guard !kinds.isEmpty else { return chat ? Wings(left: extensionWidth, right: 0) : .zero }
        let glyphFrame = AgentIndicator.glyphSize(count: kinds.count) * 1.45
        var left = innerGap + CGFloat(kinds.count) * glyphFrame + CGFloat(kinds.count - 1) * glyphSpacing + outerPad
        if chat { left += dotSize + 8 }
        let reading = AgentIndicator.shape(AgentIndicator.reading(live, mode: .current))
        let right = innerGap + textWidth(reading) + outerPad
        let wing = min(maxWing, max(minWing, left, right))
        return Wings(left: wing, right: wing)
    }

    private static func textWidth(_ string: String) -> CGFloat {
        ceil((string as NSString).size(withAttributes: [.font: readingFont]).width)
    }

    // MARK: - Update

    /// Shows what is working beside the notch described by `anchor`, or
    /// draws back in when nothing is. `animated: false` places it at once
    /// (the closing panel has just collapsed into this very shape).
    func update(anchor: NotchAnchor?, chat: Bool, live: [AgentLiveTurn], animated: Bool = true) {
        guard let anchor, anchor.isPhysical, chat || !live.isEmpty else {
            hide(animated: animated)
            return
        }
        let target = Self.wings(chat: chat, live: live)
        let kinds = Array(Set(live.map(\.kind))).sorted()
        let contentChanged = chat != self.chat || kinds != shownKinds
        self.chat = chat
        self.live = live
        let moved = self.anchor.map { $0.rect != anchor.rect } ?? true
        self.anchor = anchor

        if isShown, !isRetracting, !moved {
            // Already out: refresh the content; spring to new wings if they changed.
            if contentChanged { layoutContent(fade: !offscreen) } else { refreshReading() }
            if offscreen {
                wings = target
                layoutContent(fade: false)
                shape.path = path(for: target)
                return
            }
            if target != wings {
                let from = currentPresentationWings()
                wings = target
                layoutContent(fade: false)
                animateWings(from: from, to: target, grow: true, completion: nil)
            }
            return
        }

        // Out from the notch (or springing back out from a retraction).
        let revive = isShown && isRetracting && !moved
        generation += 1
        isRetracting = false
        if offscreen {
            let host = offscreenHost ?? {
                let host = CALayer()
                host.addSublayer(shape)
                host.addSublayer(contentHost)
                return host
            }()
            offscreenHost = host
            host.frame = CGRect(origin: .zero, size: windowFrame(for: anchor).size)
            shape.frame = host.bounds
            contentHost.frame = host.bounds
            wings = target
            isShown = true
            layoutContent(fade: false)
            shape.path = path(for: target)
            contentHost.opacity = 1
            return
        }
        let window = window ?? makeWindow()
        self.window = window
        window.setFrame(windowFrame(for: anchor), display: false)
        guard let container = window.contentView, let layer = container.layer else { return }
        shape.frame = layer.bounds
        contentHost.frame = layer.bounds
        shape.removeAllAnimations()
        contentHost.removeAllAnimations()
        let from = revive ? currentPresentationWings() : .zero
        wings = target
        isShown = true
        layoutContent(fade: false)
        startTicking()
        watchClicks()
        window.alphaValue = 1
        window.orderFrontRegardless()

        guard animated, !reduceMotion else {
            shape.path = path(for: target)
            contentHost.opacity = 1
            if animated || !revive {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.2
                fade.fillMode = .backwards
                contentHost.add(fade, forKey: "fadeIn")
            }
            return
        }
        animateWings(from: from, to: target, grow: true, completion: nil)
        contentHost.opacity = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        fade.beginTime = CACurrentMediaTime() + (revive ? 0 : 0.12)
        fade.fillMode = .backwards
        contentHost.add(fade, forKey: "fadeIn")
    }

    /// Draws the wings back into the notch (or removes them at once).
    func hide(animated: Bool) {
        if offscreen, isShown {
            isShown = false
            wings = .zero
            anchor = nil
            return
        }
        guard isShown, let window else { return }
        generation += 1
        let gen = generation
        stopTicking()
        unwatchClicks()
        let finish: () -> Void = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.window?.orderOut(nil)
            self.window?.alphaValue = 1
            self.shape.removeAllAnimations()
            self.contentHost.removeAllAnimations()
            self.glyphLayers.forEach { $0.removeAllAnimations() }
            self.dot.removeAllAnimations()
            self.isShown = false
            self.isRetracting = false
            self.wings = .zero
            self.anchor = nil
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
        let from = currentPresentationWings()
        animateWings(from: from, to: .zero, grow: false, completion: finish)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.1
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        contentHost.add(fade, forKey: "fadeOut")
    }

    // MARK: - Smoke harness

    /// Draws the indicator's layers (over a menu-bar grey) into a PNG.
    func smokeRender(to url: URL) {
        guard let layer = rootLayer else { return }
        let scale: CGFloat = 2
        let size = layer.bounds.size
        guard let context = CGContext(
            data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        context.setFillColor(NSColor(white: 0.55, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        context.scaleBy(x: scale, y: scale)
        if layer.contentsAreFlipped() {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        guard let image = context.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: - Clicks

    private func watchClicks() {
        guard clickMonitors.isEmpty else { return }
        let handler: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.clicked(at: NSEvent.mouseLocation) }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: handler) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp, handler: { event in
            handler(event)
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    private func unwatchClicks() {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
    }

    /// A click on the black wings (not the bare housing) opens the panel.
    private func clicked(at point: NSPoint) {
        guard isShown, !isRetracting, let anchor, !wings.isZero else { return }
        let rect = anchor.rect
        let body = NSRect(x: rect.minX - wings.left, y: rect.minY, width: rect.width + wings.left + wings.right, height: rect.height)
        guard body.contains(point), !rect.insetBy(dx: 1, dy: 0).contains(point) else { return }
        onClick?(!live.isEmpty)
    }

    // MARK: - Window

    private func makeWindow() -> NSPanel {
        let panel = NotchActivityWindow(contentRect: .zero)
        let container = PanelContainerView(frame: .zero)
        container.wantsLayer = true
        container.layer?.addSublayer(shape)
        container.layer?.addSublayer(contentHost)
        panel.contentView = container
        OverlaySpace.shared?.add(panel)
        return panel
    }

    /// Wide enough for the widest wings plus their swing, either side.
    private func windowFrame(for anchor: NotchAnchor) -> NSRect {
        let side = Self.pad + Self.maxWing + Self.overshoot
        return NSRect(x: anchor.rect.minX - side, y: anchor.rect.minY,
                      width: anchor.rect.width + side * 2, height: anchor.rect.height)
    }

    private var notchLeft: CGFloat { Self.pad + Self.maxWing + Self.overshoot }
    private var notchWidth: CGFloat { anchor?.rect.width ?? 0 }
    private var height: CGFloat { anchor?.rect.height ?? 32 }

    // MARK: - Content

    private func layoutContent(fade: Bool) {
        let kinds = Array(Set(live.map(\.kind))).sorted()
        let mid = height / 2
        // Glyphs, outward from the housing.
        if kinds != shownKinds {
            glyphLayers.forEach { $0.removeFromSuperlayer() }
            glyphLayers = kinds.map { makeGlyph($0, size: AgentIndicator.glyphSize(count: kinds.count)) }
            glyphLayers.forEach { contentHost.addSublayer($0) }
            shownKinds = kinds
        }
        let glyphFrame = AgentIndicator.glyphSize(count: max(1, kinds.count)) * 1.45
        var x = notchLeft - Self.innerGap
        for layer in glyphLayers.reversed() {
            layer.position = CGPoint(x: x - glyphFrame / 2, y: mid)
            x -= glyphFrame + Self.glyphSpacing
        }
        // The chat dot: alone, in the middle of its wing; with agents, past the glyphs.
        dot.isHidden = !chat
        if chat {
            dot.backgroundColor = Theme.nsColor(
                UserDefaults.standard.string(forKey: "accentColor") ?? Theme.defaultAccentHex
            ).cgColor
            let dotX = kinds.isEmpty ? notchLeft - Self.extensionWidth / 2 : x - 8 - Self.dotSize / 2 + Self.glyphSpacing
            dot.position = CGPoint(x: dotX, y: mid)
            if dot.animation(forKey: "pulse") == nil { startPulse() }
        } else {
            dot.removeAnimation(forKey: "pulse")
        }
        refreshReading()
        if fade {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 0.3
            animation.toValue = 1
            animation.duration = 0.2
            contentHost.add(animation, forKey: "contentFade")
        }
    }

    private func refreshReading() {
        guard let tint = AgentIndicator.tint(live) else {
            text.isHidden = true
            return
        }
        let reading = AgentIndicator.reading(live, mode: .current)
        let lineHeight = ceil(Self.readingFont.ascender - Self.readingFont.descender + Self.readingFont.leading)
        text.isHidden = false
        text.string = reading
        text.foregroundColor = tint.nsColor.cgColor
        text.contentsScale = window?.backingScaleFactor ?? 2
        let width = Self.textWidth(reading) + 2
        text.frame = CGRect(x: notchLeft + notchWidth + Self.innerGap, y: (height - lineHeight) / 2,
                            width: width, height: lineHeight)
        // A digit more (or fewer) changes the wing.
        let shape = AgentIndicator.shape(reading)
        if shape != readingShape {
            let old = readingShape
            readingShape = shape
            if !old.isEmpty, isShown, !isRetracting, !offscreen {
                let target = Self.wings(chat: chat, live: live)
                if target != wings {
                    let from = currentPresentationWings()
                    wings = target
                    animateWings(from: from, to: target, grow: true, completion: nil)
                }
            }
        }
    }

    private func makeGlyph(_ kind: AgentKind, size: CGFloat) -> CALayer {
        let layer = CALayer()
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()]
        let frame = size * 1.45
        layer.bounds = CGRect(x: 0, y: 0, width: frame, height: frame)
        layer.contentsGravity = .center
        layer.contentsScale = window?.backingScaleFactor ?? 2
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [kind.nsColor]))
        if let image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: kind.displayName)?
            .withSymbolConfiguration(config) {
            layer.contents = image.layerContents(forContentsScale: layer.contentsScale)
        }
        if !reduceMotion {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 0.84
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 1
            opacity.toValue = 0.7
            let breath = CAAnimationGroup()
            breath.animations = [scale, opacity]
            breath.duration = 1.2
            breath.autoreverses = true
            breath.repeatCount = .infinity
            breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(breath, forKey: "breath")
        }
        return layer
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

    private func startTicking() {
        guard tick == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshReading() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
    }

    private func stopTicking() {
        tick?.invalidate()
        tick = nil
    }

    // MARK: - Shape and motion

    /// Notch + wings: a flat top, shoulders flaring into the menu bar at both
    /// top corners (only where there is a wing), rounded bottom corners —
    /// the notch's own closed-state corners. The part over the housing is
    /// hidden behind the hardware.
    private func path(for wings: Wings) -> CGPath {
        let left = max(0, wings.left), right = max(0, wings.right)
        let body = CGRect(x: notchLeft - left, y: 0, width: notchWidth + left + right, height: height)
        let grown = min(1, max(left, right) / Self.minWing)
        let outline = NotchOutline.path(body: body, shoulder: Self.shoulder * grown, radius: min(10, height / 3))
        guard let layer = rootLayer, !layer.contentsAreFlipped() else { return outline }
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: layer.bounds.height)
        return outline.copy(using: &flip) ?? outline
    }

    /// Where a running spring has got to, so a new one continues from there.
    private func currentPresentationWings() -> Wings {
        guard let run = running, !run.frames.isEmpty else { return isShown ? wings : .zero }
        let index = min(run.frames.count - 1, max(0, Int((CACurrentMediaTime() - run.begin) * 120)))
        return run.frames[index]
    }

    private var running: (frames: [Wings], begin: CFTimeInterval)?

    private func animateWings(from: Wings, to: Wings, grow: Bool, completion: (() -> Void)?) {
        let gen = generation
        let spring = grow ? Spring(duration: 0.38, bounce: 0.22) : Spring(duration: 0.28, bounce: 0)
        let frames = Self.frames(spring: spring, from: from, to: to, overshoot: grow ? Self.overshoot : 0)
        running = (frames, CACurrentMediaTime())
        let animation = CAKeyframeAnimation(keyPath: "path")
        animation.values = frames.map { path(for: $0) }
        animation.duration = Double(max(1, frames.count - 1)) / 120
        animation.calculationMode = .linear
        shape.path = path(for: to)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.running = nil
                completion?()
            }
        }
        shape.add(animation, forKey: "grow")
        CATransaction.commit()
        // Core Animation reports completion only while it draws the window.
        if let completion {
            DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration + 0.4) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen, self.isRetracting else { return }
                    completion()
                }
            }
        }
    }

    /// A damped spring's step response (IslandMotion.Spring) from one pair of
    /// wings to another, 120 samples a second, ending exactly on `to`.
    private static func frames(spring: Spring, from: Wings, to: Wings, overshoot: CGFloat) -> [Wings] {
        func side(_ a: CGFloat, _ b: CGFloat, _ p: CGFloat) -> CGFloat {
            let v = a + (b - a) * p
            return max(0, min(v, max(a, b) + overshoot))
        }
        let step = 1.0 / 120
        var samples: [Wings] = []
        var settled = 0
        var t = 0.0
        while t <= 1.2 {
            let p = CGFloat(spring.progress(t))
            let w = Wings(left: side(from.left, to.left, p), right: side(from.right, to.right, p))
            samples.append(w)
            if abs(w.left - to.left) > 0.3 || abs(w.right - to.right) > 0.3 { settled = samples.count }
            t += step
        }
        return Array(samples.prefix(max(settled, 1))) + [to]
    }

    private typealias Spring = IslandMotion.Spring
}

/// Borderless, non-activating, above the menu bar.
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


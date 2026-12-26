import AppKit

/// Settings › General › Panel, "Blur background when open": one click-through
/// window directly behind the panel that blurs the rest of its display.
///
/// The blur is the window server's (`NSVisualEffectView`, behind-window), so it
/// needs no Screen Recording permission and costs this process nothing per
/// frame. The GPU cost follows what moves behind it, and is zero once the
/// window is ordered out. Only opacity is ever animated.
@MainActor
final class BackdropBlur {
    /// Whether the blur belongs on screen. A pinned panel is deliberately not a
    /// condition: the setting alone decides. `suspended` is another HipShot
    /// window (Settings, a file picker) being in use, which the blur could cover.
    nonisolated static func shouldShow(
        enabled: Bool, reduceTransparency: Bool, panelVisible: Bool, panelHiding: Bool, suspended: Bool
    ) -> Bool {
        enabled && !reduceTransparency && panelVisible && !panelHiding && !suspended
    }

    private var window: BackdropWindow?
    private var isShown = false
    /// Bumped by every show and hide, so the end of an old fade-out cannot
    /// order out a backdrop that has been shown again since.
    private var generation = 0

    /// Shows the blur on `screen`, directly below `panel`. Cheap to call again:
    /// it does nothing unless the display or the panel's level changed.
    func show(below panel: NSWindow, on screen: NSScreen) {
        let window = self.window ?? makeWindow()
        if isShown, window.frame == screen.frame, window.level == panel.level { return }
        window.level = panel.level
        window.setFrame(screen.frame, display: true)
        window.order(.below, relativeTo: panel.windowNumber)
        guard !isShown else { return }
        isShown = true
        generation += 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    func hide() {
        guard isShown, let window else { return }
        isShown = false
        generation += 1
        let hiding = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == hiding else { return }
                self.window?.orderOut(nil)
            }
        })
    }

    private func makeWindow() -> BackdropWindow {
        let window = BackdropWindow()
        // The panel's own Space, before the window is first ordered in.
        OverlaySpace.shared?.add(window)
        self.window = window
        return window
    }
}

private final class BackdropWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Clicks reach the app behind, so clicking away still closes the panel.
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        alphaValue = 0
        let blur = NSVisualEffectView()
        blur.material = .fullScreenUI
        blur.blendingMode = .behindWindow
        blur.state = .active
        contentView = blur
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

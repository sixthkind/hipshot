import AppKit
import SwiftUI
import Combine
import QuartzCore

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    let state = PanelState()
    private let providerStore: ProviderStore
    private let shortcutStore: ShortcutStore
    let chatStore: ChatStore // internal for the sizing smoke harness
    private var cancellables: Set<AnyCancellable> = []
    private var shortcutMonitor: Any?
    private var isHiding = false
    /// Last content height reported by the compact (no messages) layout, kept
    /// per style: the floating layout is pills + composer, the notch layout is
    /// the composer alone (its pills sit in the band beside the notch), so one
    /// style's measurement is wrong for the other.
    private var floatingCompactHeight: CGFloat?
    private var notchCompactHeight: CGFloat?
    private var lastCompactHeight: CGFloat? {
        get { notchAnchor == nil ? floatingCompactHeight : notchCompactHeight }
        set {
            if notchAnchor == nil { floatingCompactHeight = newValue } else { notchCompactHeight = newValue }
        }
    }
    /// Distinguishes "a stored chat was restored" from "the first message was
    /// sent" when the panel stops being empty — they get different growth curves.
    private var lastRestoreTick = 0
    /// Notch style: where the panel is attached while shown that way; nil in
    /// the floating style. Set by `show()`, read by hide and the resize hooks.
    private var notchAnchor: NotchAnchor?
    /// Notch style: the content height the chat last asked for, so a reopen
    /// starts at that size. Cleared when the chat empties.
    private var notchFitHeight: CGFloat?
    /// The newest request (nil = fill the maximum), applied on the next turn
    /// of the run loop; `fitScheduled` coalesces a burst of them.
    private var fitWanted: CGFloat?
    private var fitScheduled = false
    /// The height the chat itself last asked for (the terminal always asks for the
    /// maximum). Kept apart from `fitWanted`, which holds whichever mode reported
    /// last, so a switch can aim at the NEW mode's height straight away.
    private var chatFitWanted: CGFloat?
    /// True while the island's open/close spring plays: a resize now would
    /// fight the keyframes, so it waits for the end.
    private var islandAnimating = false
    /// Bumped by every island animation; an older animation's completion (which
    /// fires when a newer one replaces it) must not run.
    private var islandGeneration = 0
    /// The opening spring in flight, so a close can start from its current frame.
    private var islandOpening: (frames: [IslandMotion.Frame], begin: CFTimeInterval)?
    /// The small extension left of the notch that says a reply is still being
    /// made while the notch panel is closed.
    private let activity = NotchActivityIndicator()
    /// The optional blur over the rest of the panel's display.
    private let backdrop = BackdropBlur()
    /// The HipShot window (Settings, a file picker) the blur is making way for.
    private weak var backdropSuspender: NSWindow?
    /// When the active desktop last changed.
    private var lastSpaceChange = Date.distantPast
    /// When the panel last opened. A desktop change reported right after it
    /// (showing its private Space, or opening onto another desktop's app)
    /// isn't the user switching away, so it doesn't close the panel.
    private var lastShownAt = Date.distantPast
    /// How long a focus loss waits for a desktop change that may be about to
    /// be reported (the two notifications arrive in no fixed order), and how
    /// far back one still counts as its cause.
    private static let focusLossGrace: TimeInterval = 0.25
    private static let spaceChangeWindow: TimeInterval = 0.6
    /// The open animation starts from the notch plus these wings (the
    /// indicator's, when it was out).
    private var openFromWings = NotchActivityIndicator.Wings.zero
    /// The next fit comes from a history restore: use the slower curve.
    private var fitIsRestore = false
    /// Animated resizes the controller has running. AppKit reports an
    /// animated setFrame as a live resize, which must not be taken for the
    /// user dragging an edge and saved as their preferred size.
    private var programmaticResizes = 0
    /// Floating style: the live resize in progress is the user's drag.
    private var userLiveResize = false
    /// Notch style: the user is dragging the island's bottom edge
    /// (`resizeHandle`); the panel's own fit growth waits until they let go.
    private var userResizing = false
    private var dragStartHeight: CGFloat = 0
    /// Notch style's resize grip on the island's visible bottom edge. The
    /// window's own edge is 12pt lower (the transparent swing margin), so the
    /// notch style turns window-edge resizing off and resizes from here.
    private lazy var resizeHandle: NotchResizeHandle = {
        let handle = NotchResizeHandle()
        handle.isHidden = true
        handle.onBegin = { [weak self] in self?.notchResizeBegan() }
        handle.onDrag = { [weak self] delta in self?.notchResizeMoved(by: delta) }
        handle.onEnd = { [weak self] in self?.notchResizeEnded() }
        return handle
    }()
    /// The style the panel was last shown in, to notice a Settings change.
    private var shownStyle: PanelStyle?
    /// The chat's hosting view. The panel's content view is a container
    /// around it, so the notch style can keep a margin for the open swing.
    private var hostingView: NSView!
    /// Notch style: the black island drawn behind the chat while it opens or
    /// closes, free to swing into the margin. Empty at rest — SwiftUI draws
    /// the resting island itself.
    private let islandLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = NSColor.black.cgColor
        layer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        return layer
    }()
    /// Transparent margin around the notch-style island (sides and bottom)
    /// that gives the opening swing room to pass full size.
    private static let notchMargin = IslandMotion.overshootLimit

    // Delta 2 (4a): 520pt min width keeps the header pills from colliding with
    // long model names; 120pt empty-min gives the input capsule breathing room.
    private static let minWidth: CGFloat = 520
    private static let compactMinHeight: CGFloat = 120
    /// Notch style's compact layout is just the composer (measured: 71pt once
    /// settled). The first open, before the layout has reported, uses this, so
    /// the window needs no correction; the floor stops a degenerate report.
    private static let notchCompactEstimate: CGFloat = 71
    private static let notchCompactMinHeight: CGFloat = 48
    /// Notch style, with messages: the least the panel shrinks to while it
    /// fits its content (the floating style's 320pt minimum would stop a short
    /// chat from staying short).
    private static let notchFitMinHeight: CGFloat = 100
    private static let expandedMinHeight: CGFloat = 320
    private static let defaultExpandedHeight: CGFloat = 440
    private static let defaultWidth: CGFloat = 580

    /// User's preferred height for the expanded (has messages) state. Clamped on
    /// read: values below the minimum may persist from before minimums were
    /// enforced (see windowWillResize).
    private var expandedHeight: CGFloat {
        get {
            let stored = UserDefaults.standard.double(forKey: "panelExpandedHeight")
            // The notch style lets its maximum go as low as its fit floor (a
            // drag on the island's edge chooses it); the floating style keeps
            // its larger minimum.
            let floor = notchAnchor == nil ? Self.expandedMinHeight : Self.notchFitMinHeight
            return stored > 0 ? max(stored, floor) : Self.defaultExpandedHeight
        }
        set { UserDefaults.standard.set(newValue, forKey: "panelExpandedHeight") }
    }

    /// User's preferred width, remembered the same way the expanded height is —
    /// the panel used to launch at a hardcoded width every time, so any width the
    /// user dragged to was silently lost on quit. Unlike the height there is only
    /// one value: width doesn't change between the compact and expanded states.
    private var panelWidth: CGFloat {
        get {
            let stored = UserDefaults.standard.double(forKey: "panelWidth")
            return stored > 0 ? max(stored, Self.minWidth) : Self.defaultWidth
        }
        set { UserDefaults.standard.set(newValue, forKey: "panelWidth") }
    }

    /// The live minimum content size — 520×320 with messages, 520×120 empty (4a).
    private var minContentSize: NSSize {
        NSSize(
            width: Self.minWidth,
            height: chatStore.messages.isEmpty
                ? compactFloor
                : (notchAnchor == nil ? Self.expandedMinHeight : Self.notchFitMinHeight)
        )
    }

    /// The compact state: an empty chat, in chat mode. Terminal mode always
    /// has the full-size body, whatever the chat holds.
    private var isCompact: Bool {
        chatStore.messages.isEmpty && state.mode == .chat
    }

    /// Smallest the empty chat's content may be, per style.
    private var compactFloor: CGFloat {
        notchAnchor == nil ? Self.compactMinHeight : Self.notchCompactMinHeight
    }

    /// The empty chat's content height: what the layout last reported, else
    /// the style's starting size.
    private var compactContentHeight: CGFloat {
        lastCompactHeight ?? (notchAnchor == nil ? Self.compactMinHeight : Self.notchCompactEstimate)
    }

    init(providerStore: ProviderStore, shortcutStore: ShortcutStore) {
        self.providerStore = providerStore
        self.shortcutStore = shortcutStore
        self.chatStore = ChatStore(providerStore: providerStore, shortcutStore: shortcutStore)
        super.init()
        // After a relaunch the idle clock runs from the restored chat's last save.
        lastClosedAt = chatStore.recent.first?.updatedAt ?? Date()
        // The launch resume already bumped the tick; only later restores count.
        lastRestoreTick = chatStore.restoreTick

        // Grow to the remembered height when the first message lands; the shrink
        // back to compact is driven by the ChatView height report.
        chatStore.$messages
            .map(\.isEmpty)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] empty in
                guard let self else { return }
                self.emptinessChanged(empty && self.state.mode == .chat)
            }
            .store(in: &cancellables)

        // Terminal mode is the full-size body; leaving it with an empty chat
        // returns to the compact one.
        state.modeChanged
            .sink { [weak self] _ in
                guard let self else { return }
                // Opening terminal mode in plain-shell mode starts a shell in
                // the home folder, like opening Terminal on macOS.
                if self.state.mode == .terminal { TerminalSessionStore.shared.ensureSession() }
                self.panel.attachablePasteEnabled = self.state.mode == .chat
                guard self.chatStore.messages.isEmpty else {
                    self.reconcileLargeForMode()
                    return
                }
                self.emptinessChanged(self.state.mode == .chat)
            }
            .store(in: &cancellables)

        // A desktop change hands focus to another app; that is not the user
        // clicking away (see focusLeft). With "Close when switching desktops"
        // on (the default) it hides the panel instead, unless pinned — also
        // when the panel was up but not focused, which no focus loss reports.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.lastSpaceChange = Date()
                    if AppDefaults.closeOnDesktopChange, !self.state.pinned,
                       Date().timeIntervalSince(self.lastShownAt) > Self.spaceChangeWindow {
                        self.hide()
                    }
                }
            }
            .store(in: &cancellables)

        // A reply starting or ending decides whether the extension shows.
        chatStore.$isStreaming
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateActivity() } }
            .store(in: &cancellables)

        // A coding agent starting, working or finishing: the indicator's wings.
        AgentMonitor.shared.$snapshot
            .map(\.live)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateActivity() } }
            .store(in: &cancellables)

        // A click on the indicator: the agents page when agents are at work,
        // otherwise the chat whose reply is streaming.
        activity.onClick = { [weak self] agents in
            guard let self else { return }
            if agents, AgentMonitor.isEnabled { self.state.mode = .agents }
            if !self.panel.isVisible || self.isHiding { self.show() } else { self.state.focusBump += 1 }
        }

        // A Panel style change while the panel is up closes it; the next open
        // uses the new style.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateActivity()
                    self?.updateBackdrop()
                    guard let self, let shown = self.shownStyle, shown != PanelStyle.current,
                          self.panel.isVisible else { return }
                    self.hide()
                }
            }
            .store(in: &cancellables)

        // Settings and file pickers can sit below the blur, so it makes way
        // while one is in use. Popovers have no title bar and don't count.
        // Delivered synchronously: a picker's modal loop can hold up the main
        // queue until it closes.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let window = note.object as? NSWindow else { return }
                    if window is FloatingPanel {
                        self.backdropSuspender = nil
                    } else if window is NSSavePanel || window.styleMask.contains(.titled) {
                        self.backdropSuspender = window
                    } else {
                        return
                    }
                    self.updateBackdrop()
                }
            }
            .store(in: &cancellables)
        // On the next turn, so closing Settings along with the panel finds the
        // panel already hiding and doesn't flash the blur.
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let window = note.object as? NSWindow,
                          window === self.backdropSuspender else { return }
                    self.backdropSuspender = nil
                    self.updateBackdrop()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: NSWorkspace.shared.notificationCenter
                .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateBackdrop() } }
            .store(in: &cancellables)
    }

    /// Shows, moves or hides the background blur to match the setting and the
    /// panel. Safe to call often: it does nothing when nothing changed.
    private func updateBackdrop() {
        // Before the first show there is no panel; don't build it for this.
        guard shownStyle != nil else { return }
        let wanted = BackdropBlur.shouldShow(
            enabled: AppDefaults.blurBackground,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            panelVisible: panel.isVisible,
            panelHiding: isHiding,
            suspended: backdropSuspender != nil
        )
        if wanted, let screen = panel.screen {
            backdrop.show(below: panel, on: screen)
        } else {
            backdrop.hide()
        }
    }

    private lazy var panel: FloatingPanel = {
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: expandedHeight))
        // Not part of any desktop: a desktop swipe must not leave it behind.
        OverlaySpace.shared?.add(panel)
        // Minimum size is enforced in windowWillResize, NOT via contentMinSize:
        // NSHostingView (even with sizingOptions = []) clears the window's
        // min/max constraints to zero during layout, so contentMinSize writes
        // are silently discarded once the content view is attached.
        panel.delegate = self
        // The panel's key-equivalent path misses ⇧⌘[ and ⇧⌘] on a real keyboard
        // (⌥⌘←/→ and ⌘T arrive there fine), so something upstream consumes
        // them. A local monitor sees the event before any of that.
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel,
                  let shortcut = FloatingPanel.shortcut(for: event),
                  self.panel.onShortcut?(shortcut) == true else { return event }
            return nil
        }
        panel.onShortcut = { [weak self] shortcut in
            guard let self else { return false }
            let terminalOn = AppDefaults.terminalEnabled
            let terminals = TerminalSessionStore.shared
            switch shortcut {
            case .toggleLarge:
                guard self.canToggleLarge else { return false }
                self.toggleLarge()
            case .newTab:
                // Terminal mode only; in chat ⌘T is not ours.
                guard terminalOn, self.state.mode == .terminal else { return false }
                terminals.newSession()
            case .openSelector:
                if self.state.mode == .terminal, !terminalOn { return false }
                // No focusBump: focus belongs to the popover that opens.
                self.state.selectorRequest += 1
                return true
            case .closeTab:
                // Terminal mode only; elsewhere the key falls to the menu's
                // ⌘W (hide the panel / close Settings).
                guard terminalOn, self.state.mode == .terminal, let active = terminals.active else { return false }
                // Mode first when it is the last tab: an empty terminal mode
                // would start a fresh shell for itself.
                if terminals.isLastSession(active) { self.state.mode = .chat }
                terminals.closeActive()
            case .copyResponse:
                // Something selected (composer, a reply, a bubble): ordinary Copy.
                guard self.state.mode == .chat, !Self.hasSelectionToCopy(),
                      self.chatStore.messages.contains(where: { $0.role == .assistant && !$0.text.isEmpty })
                else { return false }
                // No focusBump: copying leaves focus where it is.
                self.state.copyResponseRequest += 1
                return true
            case .biggerText, .smallerText:
                let delta = shortcut == .biggerText ? 1 : -1
                switch self.state.mode {
                case .chat: TextSize.stepChat(by: delta)
                case .terminal: TextSize.stepTerminal(by: delta)
                case .agents: return false
                }
                // No focusBump: resizing leaves focus where it is.
                return true
            case .toggleBlur:
                // Reduce Transparency forces it off, as in Settings.
                guard !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return false }
                // The defaults observer applies it (updateBackdrop).
                UserDefaults.standard.set(!AppDefaults.blurBackground, forKey: AppDefaults.blurBackgroundKey)
                // No focusBump: focus stays where it is.
                return true
            case .editPrompt, .retry:
                // Same gate as the buttons (they ride the last row), and not
                // mid-reply: the keys then fall through as if unbound.
                guard self.state.mode == .chat, self.chatStore.canRerunLastTurn,
                      !self.chatStore.isStreaming else { return false }
                if shortcut == .retry {
                    self.chatStore.retryLastTurn()
                } else {
                    self.state.editPromptRequest += 1
                }
            case .nextProject:
                // Terminal mode only.
                guard terminalOn, self.state.mode == .terminal else { return false }
                terminals.cycleProject(by: 1)
            case .toggleMode:
                guard terminalOn else { return false }
                self.state.mode = self.state.mode == .terminal ? .chat : .terminal
            case .toggleAgents:
                guard AgentMonitor.isEnabled || self.state.mode == .agents else { return false }
                self.state.toggleAgents()
            case .previous, .next:
                let delta = shortcut == .next ? 1 : -1
                if self.state.mode == .agents {
                    // Agents: step through Today / 7 days / 30 days.
                    let periods = AgentPeriod.allCases
                    let index = periods.firstIndex(of: self.state.agentPeriod) ?? 0
                    self.state.agentPeriod = periods[(index + delta + periods.count) % periods.count]
                } else if self.state.mode == .terminal {
                    guard terminalOn else { return false }
                    // Tabs wrap around, like Terminal and Safari.
                    let sessions = terminals.sessions
                    if sessions.count > 1, let index = sessions.firstIndex(where: { $0.id == terminals.active?.id }) {
                        terminals.select(sessions[(index + delta + sessions.count) % sessions.count])
                    }
                } else {
                    // Chat: left goes back in time (an older conversation),
                    // right forward (a newer one). History is newest-first,
                    // so older is +1.
                    self.chatStore.stepConversation(-delta)
                }
            }
            self.state.focusBump += 1
            return true
        }
        panel.onCancel = { [weak self] in
            guard let self else { return }
            // Esc belongs to the program in the terminal.
            if self.state.mode == .terminal, TerminalSessionStore.shared.active != nil,
               !TerminalSessionStore.shared.showingPicker { return }
            self.dismiss()
        }
        panel.onAttachablePaste = {
            NotificationCenter.default.post(name: .hipshotAttachPasteboard, object: nil)
        }
        let hostingView = NSHostingView(
            rootView: ChatView(
                state: state,
                store: chatStore,
                providerStore: providerStore,
                shortcutStore: shortcutStore,
                onClose: { [weak self] in self?.dismiss() },
                onCompactHeightChange: { [weak self] height in self?.compactHeightChanged(height) },
                onFitHeightChange: { [weak self] wanted in self?.fitHeightChanged(wanted) }
            )
        )
        // CRITICAL for typing latency: with the default sizingOptions, every
        // intrinsic-size invalidation from the multiline input field made
        // AppKit re-ask the root for a fitting size, which re-measured the
        // ENTIRE transcript (~8,700 CoreText measurements per keystroke).
        // Window size is managed explicitly (setContentHeight/contentMinSize),
        // so the hosting view must not propagate SwiftUI sizes to the window.
        hostingView.sizingOptions = []
        // The hidden titlebar of the .titled/.fullSizeContentView panel produces
        // a ~32pt top safe-area inset. SwiftUI would lay content out below it —
        // pushing the pills down and (in the compact state, whose height report
        // can't see the inset) squeezing the input capsule out the bottom edge.
        // The panel draws its own chrome; content owns the full frame.
        hostingView.safeAreaRegions = []
        hostingView.autoresizingMask = [.width, .height]
        self.hostingView = hostingView
        // The container is what the presentation animates (floating style's
        // scale/rise) and what holds the notch style's island layer.
        let container = PanelContainerView(frame: panel.contentRect(forFrameRect: panel.frame))
        container.wantsLayer = true
        hostingView.frame = container.bounds
        container.addSubview(hostingView)
        container.layer?.insertSublayer(islandLayer, at: 0)
        container.addSubview(resizeHandle)
        panel.contentView = container
        hostingView.wantsLayer = true
        return panel
    }()

    /// The window level the chat panel is at right now. Windows that must open
    /// in front of it (Settings) match it: the notch style sits above the
    /// floating style's level.
    var windowLevel: NSWindow.Level {
        notchAnchor == nil ? .floating : Self.notchLevel
    }

    /// Fired when the panel's level changes (a style switch), so a window that
    /// has to stay in front of it can follow.
    var onWindowLevelChange: ((NSWindow.Level) -> Void)?

    /// Notch style's level: above the menu bar, so the island can sit over it.
    static let notchLevel = NSWindow.Level.statusBar

    /// "Did anything actually appear on screen?" — the question `--smoke-firstrun`
    /// asks, and the one a new user is really asking when they double-click.
    var isPanelOnScreen: Bool { panel.isVisible }

    /// Fired on USER-initiated dismissals only (hotkey, Esc, ⌘W, close button) —
    /// AppDelegate hooks it to close the Settings window along with the panel.
    /// The focus-loss auto-hide (`windowDidResignKey`) calls `hide()` directly
    /// and must NOT fire this: it triggers exactly when the user clicks into
    /// another app, e.g. to copy an API key for the Settings window.
    var onUserDismiss: (() -> Void)?

    /// Pin is the one explicit "keep HipShot around" — AppDelegate consults it
    /// before the deactivation dismissal.
    var isPinned: Bool { state.pinned }

    /// A user saying "go away", as opposed to the panel merely losing relevance.
    /// Whether ⌘C has a selection to copy: asks the focused responder chain
    /// whether its own Copy is enabled right now (an NSTextView enables it
    /// only with a non-empty selection — the composer, a reply, a bubble).
    static func hasSelectionToCopy() -> Bool {
        let action = #selector(NSText.copy(_:))
        guard let target = NSApp.target(forAction: action) as AnyObject? else { return false }
        let probe = NSMenuItem(title: "Copy", action: action, keyEquivalent: "")
        if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(probe) }
        if let validator = target as? NSUserInterfaceValidations { return validator.validateUserInterfaceItem(probe) }
        return true // copies without saying when: leave ⌘C to it
    }

    func dismiss() {
        onUserDismiss?()
        hide()
    }

    func toggle() {
        if !panel.isVisible {
            show()
        } else if NSApp.keyWindow != nil {
            // Focus is somewhere in HipShot — the panel itself, Settings, or a
            // popover. The hotkey means "go away" and must work in ONE press;
            // keying on panel.isKeyWindow made the first press merely raise the
            // panel over an open Settings window.
            dismiss()
        } else {
            // Visible but the app is unfocused (pinned mode — deactivation hides
            // everything else): the hotkey pulls focus back first; a second
            // press then dismisses.
            OverlaySpace.shared?.prepareToShow()
            panel.makeKeyAndOrderFront(nil)
            verifyOnScreen()
            state.focusBump += 1
        }
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Builds the panel and lays it out once, without showing it — called shortly
    /// after launch so the first hotkey press skips all cold construction.
    func prewarm() {
        _ = panel
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    // Summon: fade + scale 0.97→1 + rise from 8pt below. Dismiss: quick fade with
    // a slight shrink. The scale/rise is a Core Animation transform on the content
    // layer — NEVER animate the real window frame: every frame of a window resize
    // re-runs full SwiftUI layout and backdrop compositing (this was a visible
    // hitch with long transcripts). Both collapse to opacity-only under Reduce
    // Motion.
    /// When the panel was last closed (or, after a launch, when the resumed chat
    /// was last saved). The "new chat after…" clock runs from here and only here.
    var lastClosedAt = Date()

    /// Opening after the configured time closed starts a fresh chat; the old one
    /// stays in History (`newChat()` saves it). Chat mode only, and never while a
    /// reply is still coming in. Returns whether it reset (for the smoke test).
    @discardableResult
    func resetChatIfIdle(now: Date = Date()) -> Bool {
        guard state.mode == .chat, !chatStore.isStreaming, !chatStore.messages.isEmpty else { return false }
        guard NewChatTimeout.current.isExpired(closedFor: now.timeIntervalSince(lastClosedAt)) else { return false }
        chatStore.newChat()
        return true
    }

    func show() {
        lastShownAt = Date()
        resetChatIfIdle()
        // Start from the normal frame; the expanded size, if chosen, is applied
        // below once the panel is laid out and before it is shown.
        snapOutOfLarge()
        isHiding = false
        // Notch style: the panel is back at the notch, and its band shows
        // what the wings did. Opening grows from their shape rather than from
        // the bare notch. (The floating style leaves the indicator out.)
        if PanelStyle.current == .notch {
            openFromWings = activity.isShown ? activity.wings : .zero
            activity.hide(animated: false)
        } else {
            openFromWings = .zero
        }
        panel.contentView?.layer?.removeAllAnimations()
        panel.contentView?.layer?.mask = nil
        resetIslandLayers()
        if PanelStyle.current == .notch {
            showAtNotch()
            return
        }
        if shownStyle == .notch {
            // Back from the notch style: drop its inset and extra width.
            leaveNotchStyle()
        }
        shownStyle = .floating
        if isCompact {
            setContentHeight(compactContentHeight, animated: false)
        }
        position()
        enterLargeInstantly()
        panel.alphaValue = 0
        OverlaySpace.shared?.prepareToShow()
        panel.makeKeyAndOrderFront(nil)
        updateBackdrop()
        verifyOnScreen()
        if !reduceMotion, let layer = panel.contentView?.layer {
            layer.add(
                Self.transformAnimation(
                    from: Self.scaledTransform(for: layer, scale: 0.97, rise: 8, flipped: panel.contentView?.isFlipped ?? true),
                    to: CATransform3DIdentity,
                    duration: 0.20,
                    timing: CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                ),
                forKey: "present"
            )
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        state.focusBump += 1
    }

    /// After a show: if the panel is not actually on screen (its private Space
    /// was hidden by a sleep/wake), heal the Space. See OverlaySpace.
    /// `completion` is for the smoke harness.
    func verifyOnScreen(completion: ((Bool) -> Void)? = nil) {
        guard let overlay = OverlaySpace.shared else { completion?(true); return }
        overlay.verifyShown(panel, stillWanted: { [weak self] in
            guard let self else { return false }
            return self.panel.isVisible && !self.isHiding
        }, completion: completion)
    }

    func hide() {
        guard panel.isVisible, !isHiding else { return }
        isHiding = true
        updateBackdrop()
        lastClosedAt = Date()
        finishLargeAnimationNow()
        if let anchor = notchAnchor {
            hideIntoNotch(anchor)
            return
        }
        if !reduceMotion, let layer = panel.contentView?.layer {
            // Closed while the open animation is still playing: continue from
            // where it has got to rather than jumping to the resting state.
            let from = layer.presentation()?.transform ?? CATransform3DIdentity
            layer.removeAnimation(forKey: "present")
            let shrink = Self.transformAnimation(
                from: from,
                to: Self.scaledTransform(for: layer, scale: 0.98, rise: 0, flipped: true),
                duration: 0.11,
                timing: CAMediaTimingFunction(name: .easeIn)
            )
            shrink.fillMode = .forwards
            shrink.isRemovedOnCompletion = false
            layer.add(shrink, forKey: "dismiss")
        }
        NSAnimationContext.runAnimationGroup({ [weak self] context in
            context.duration = 0.11
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self?.panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isHiding else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
                self.panel.contentView?.layer?.removeAllAnimations()
                self.isHiding = false
            }
        })
    }

    // MARK: - Notch style

    /// Shows the island's resize grip on its bottom edge when the notch panel
    /// is open with a conversation (an empty chat sizes itself to its content).
    private func updateResizeHandle(hasMessages: Bool? = nil) {
        let wanted = notchAnchor != nil && panel.isVisible && !isHiding && !islandAnimating && !sizeLocked
            && (hasMessages ?? !isCompact)
        if wanted {
            let island = hostingView.frame
            resizeHandle.frame = NSRect(
                x: island.minX + NotchOutline.bottomRadius,
                // Just inside the edge: the window is transparent below the
                // island, and clicks there pass through to what is behind.
                y: island.maxY - NotchResizeHandle.thickness,
                width: max(0, island.width - NotchOutline.bottomRadius * 2),
                height: NotchResizeHandle.thickness
            )
        }
        resizeHandle.isHidden = !wanted
    }

    private func notchResizeBegan() {
        userResizing = true
        dragStartHeight = panel.contentRect(forFrameRect: panel.frame).height - notchExtraHeight
    }

    /// `delta` is how far the pointer has moved down since the drag began.
    private func notchResizeMoved(by delta: CGFloat) {
        guard userResizing, let anchor = notchAnchor else { return }
        let screenHeight = NSScreen.screens.first { $0.frame.intersects(anchor.rect) }?.frame.height
            ?? NSScreen.main?.frame.height ?? 800
        let maximum = screenHeight - notchExtraHeight - 40
        let height = min(max(dragStartHeight + delta, Self.notchFitMinHeight), maximum)
        setContentHeight(height, animated: false)
    }

    /// The dragged height becomes the most the panel grows to; then the panel
    /// fits its content again within it.
    private func notchResizeEnded() {
        guard userResizing else { return }
        userResizing = false
        expandedHeight = panel.contentRect(forFrameRect: panel.frame).height - notchExtraHeight
        applyFit()
    }

    /// The indicator beside the notch: the chat dot while the notch panel is
    /// closed and a reply is still streaming; the agents' wings while a coding
    /// agent works and the panel is not open at the notch (whose band shows
    /// them then). Drawn back into the notch when neither applies.
    private func updateActivity() {
        // The close animation hands over to the indicator when it lands.
        guard !isHiding else { return }
        let openAtNotch = panel.isVisible && notchAnchor != nil
        let chat = notchAnchor != nil && shownStyle == .notch && PanelStyle.current == .notch
            && !panel.isVisible && chatStore.isStreaming
        let live = openAtNotch ? [] : liveAgents
        let anchor = chat ? notchAnchor : indicatorAnchor
        activity.update(anchor: anchor, chat: chat, live: live,
                        animated: PanelStyle.current == .notch || !live.isEmpty || activity.isShown)
    }

    /// Agent turns the indicator shows (none when it is switched off).
    private var liveAgents: [AgentLiveTurn] {
        AgentIndicator.isEnabled ? AgentMonitor.shared.snapshot.live : []
    }

    /// The notch the agents' wings sit beside: the panel's, when it has a real
    /// one; otherwise the notched screen's (the floating style, or a panel on
    /// an external display).
    private var indicatorAnchor: NotchAnchor? {
        if let notchAnchor, notchAnchor.isPhysical { return notchAnchor }
        let notched = NSScreen.screens.filter { $0.safeAreaInsets.top > 0 }
        let mouse = NSEvent.mouseLocation
        let screen = notched.first { NSMouseInRect(mouse, $0.frame, false) } ?? notched.first
        return screen.map { NotchAnchor.anchor(on: $0) }
    }

    /// Opens attached to the notch of the screen under the pointer: a black
    /// outline that springs from notch size to the full panel. Animates a mask
    /// on the content layer, never the window frame (see the note on show()).
    private func showAtNotch() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let anchor = NotchAnchor.anchor(on: screen)
        notchAnchor = anchor
        shownStyle = .notch
        panel.level = Self.notchLevel
        onWindowLevelChange?(Self.notchLevel)
        panel.allowsAboveMenuBar = true
        // Resized from the island's own bottom edge instead (resizeHandle).
        panel.setResizable(false)
        // Pinned to the notch. Leaving out the drag strip isn't enough: the
        // hidden titlebar, right where the toolbar sits, drags on its own.
        panel.isMovable = false
        resizeHandle.isHidden = true
        // No system shadow on the island: AppKit derives it from the window's
        // contents and refreshes it lazily, so while the outline springs open
        // or shut it lags behind, then snaps to the final shape (a visible
        // pop-in). A black island against the menu bar does not need one.
        panel.hasShadow = false
        state.notchInset = anchor.topInset
        state.notchWidth = anchor.rect.width

        let margin = Self.notchMargin
        func place(content: CGFloat) {
            let size = panel.frameRect(forContentRect: NSRect(
                x: 0, y: 0,
                width: panelWidth + NotchOutline.shoulder * 2 + margin * 2,
                height: content + anchor.topInset + margin
            )).size
            panel.setFrame(notchFrame(
                width: min(size.width, screen.frame.width),
                height: min(size.height, screen.frame.height),
                anchor: anchor, screen: screen
            ), display: false)
            // The island hangs inside a margin on its sides and bottom; the
            // autoresizing mask keeps that margin through later height changes.
            if let container = panel.contentView {
                hostingView.frame = NSRect(
                    x: margin, y: container.isFlipped ? 0 : margin,
                    width: container.bounds.width - margin * 2,
                    height: container.bounds.height - margin
                )
            }
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        let content = isCompact
            ? compactContentHeight
            : min(notchFitHeight ?? expandedHeight, expandedHeight)
        place(content: content)
        // The spring below is computed for the size at this moment and ends
        // on it, so the size must be right before it starts: anything that
        // resizes the window while it plays shows as a snap at the end. What
        // the chat remembered may be stale or unknown (the first open after
        // launch with a resumed chat), but the layout pass above has just
        // measured what it needs.
        if !isCompact {
            let fit = min(max(fitWanted ?? expandedHeight, Self.notchFitMinHeight), expandedHeight)
            notchFitHeight = fit
            if abs(fit - content) > 1 { place(content: fit) }
        }

        enterLargeInstantly()
        panel.alphaValue = 1
        OverlaySpace.shared?.prepareToShow()
        panel.makeKeyAndOrderFront(nil)
        updateBackdrop()
        verifyOnScreen()
        if reduceMotion {
            panel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                panel.animator().alphaValue = 1
            }
        } else {
            animateIsland(anchor: anchor, opening: true, wings: openFromWings) { [weak self] in
                self?.resetIslandLayers()
                self?.updateResizeHandle()
            }
        }
        if reduceMotion { updateResizeHandle() }
        state.focusBump += 1
    }

    /// Shrinks back into the notch, then orders out.
    private func hideIntoNotch(_ anchor: NotchAnchor) {
        resizeHandle.isHidden = true
        // Closed mid-reply or while an agent works: collapse into the notch
        // plus the indicator's wings, with the indicator already in place
        // when it lands.
        let chat = anchor.isPhysical && chatStore.isStreaming
        let live = anchor.isPhysical ? liveAgents : []
        let wings = NotchActivityIndicator.wings(chat: chat, live: live)
        let finish: () -> Void = { [weak self] in
            guard let self, self.isHiding else { return }
            if !wings.isZero {
                self.activity.update(anchor: anchor, chat: chat && self.chatStore.isStreaming,
                                     live: self.liveAgents, animated: false)
            }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.panel.contentView?.layer?.removeAllAnimations()
            self.resetIslandLayers()
            self.isHiding = false
            // Closed mid-reply: leave the extension beside the notch.
            self.updateActivity()
        }
        guard !reduceMotion else {
            NSAnimationContext.runAnimationGroup({ [weak self] context in
                context.duration = 0.11
                self?.panel.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated(finish) })
            return
        }
        animateIsland(anchor: anchor, opening: false, wings: wings, completion: finish)
    }

    /// Plays the island's spring between the notch and the open panel. The
    /// black island layer (in the container, free to swing into the margin)
    /// and the chat's clip mask follow the same frames; the chat fades in
    /// just after the island starts opening, and fades out first on closing.
    private func animateIsland(
        anchor: NotchAnchor, opening: Bool, wings: NotchActivityIndicator.Wings = .zero,
        completion: @escaping () -> Void
    ) {
        guard let containerLayer = panel.contentView?.layer, let hostLayer = hostingView.layer else {
            completion()
            return
        }
        let island = hostingView.frame
        let openBody = CGSize(width: island.width - NotchOutline.shoulder * 2, height: island.height)
        let notchBody = anchor.rect.size
        // Closing while the open spring is still playing: start from the frame
        // it has reached (size, corners, chat opacity) instead of jumping to open.
        var closeFrom = openBody
        var closeShape: CGFloat = 1
        var chatOpacity: Float = 1
        if !opening, islandAnimating, let run = islandOpening, !run.frames.isEmpty {
            let index = min(run.frames.count - 1, max(0, Int((CACurrentMediaTime() - run.begin) * 120)))
            closeFrom = run.frames[index].size
            closeShape = run.frames[index].shape
            chatOpacity = hostLayer.presentation()?.opacity ?? 1
        }
        let motion = IslandMotion.frames(
            from: opening ? notchBody : closeFrom,
            to: opening ? openBody : notchBody,
            opening: opening,
            startShape: closeShape
        )
        islandGeneration += 1
        let generation = islandGeneration
        islandLayer.removeAllAnimations()
        hostLayer.removeAnimation(forKey: "islandFade")
        hostLayer.mask?.removeAllAnimations()
        islandOpening = opening ? (motion.frames, CACurrentMediaTime()) : nil
        // The closed end keeps the indicator's wings beside the notch.
        func closedness(_ frame: IslandMotion.Frame) -> CGFloat { 1 - min(1, max(0, frame.shape)) }
        // Island paths in container coordinates (top edge = island top).
        let islandTop = panel.contentView?.isFlipped == true ? island.minY : containerLayer.bounds.height - island.maxY
        let islandPaths: [CGPath] = motion.frames.map { frame in
            var shift = CGAffineTransform(translationX: 0, y: islandTop)
            let path = NotchOutline.island(
                midX: island.midX, frame: frame, notchHeight: anchor.rect.height,
                leftExtra: wings.left * closedness(frame), rightExtra: wings.right * closedness(frame)
            )
            return orientedPath(path.copy(using: &shift) ?? path, in: containerLayer)
        }
        // The same outline in the chat's own coordinates, for its clip.
        let maskPaths: [CGPath] = motion.frames.map { frame in
            orientedPath(
                NotchOutline.island(
                    midX: island.width / 2, frame: frame, notchHeight: anchor.rect.height,
                    leftExtra: wings.left * closedness(frame), rightExtra: wings.right * closedness(frame)
                ),
                in: hostLayer
            )
        }

        islandLayer.frame = containerLayer.bounds
        islandLayer.path = islandPaths.last
        let mask = CAShapeLayer()
        mask.frame = hostLayer.bounds
        mask.path = maskPaths.last
        hostLayer.mask = mask

        func keyframes(_ paths: [CGPath]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: "path")
            animation.values = paths
            animation.duration = motion.duration
            animation.calculationMode = .linear
            return animation
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        if opening {
            fade.fromValue = 0
            fade.toValue = 1
            fade.beginTime = CACurrentMediaTime() + 0.06
            fade.duration = 0.2
            fade.fillMode = .backwards
        } else {
            fade.fromValue = chatOpacity
            fade.toValue = 0
            fade.duration = 0.12
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
        }
        fade.timingFunction = CAMediaTimingFunction(name: opening ? .easeOut : .easeIn)

        CATransaction.begin()
        islandAnimating = true
        // Runs once, from whichever fires first: Core Animation's completion, or
        // the fallback below. CA only reports completion while it is actually
        // drawing the window; if it is not (display asleep, window occluded, a
        // starved render server), the panel must still finish closing instead of
        // staying on screen with `islandAnimating` stuck on.
        var completed = false
        let complete: () -> Void = { [weak self] in
            guard let self, !completed, generation == self.islandGeneration else { return }
            completed = true
            self.islandOpening = nil
            self.islandAnimating = false
            completion()
            // A size the chat asked for while the spring played.
            self.applyFit()
        }
        CATransaction.setCompletionBlock { MainActor.assumeIsolated(complete) }
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration + 0.4) { MainActor.assumeIsolated(complete) }
        islandLayer.add(keyframes(islandPaths), forKey: "island")
        mask.add(keyframes(maskPaths), forKey: "island")
        hostLayer.add(fade, forKey: "islandFade")
        CATransaction.commit()
    }

    /// Clears everything the island animation leaves on the layers.
    private func resetIslandLayers() {
        islandLayer.removeAllAnimations()
        islandLayer.path = nil
        hostingView?.layer?.removeAnimation(forKey: "islandFade")
        hostingView?.layer?.mask = nil
    }

    /// Panel frame centered on the notch with its top on the screen's top
    /// edge, kept on the screen horizontally.
    private func notchFrame(width: CGFloat, height: CGFloat, anchor: NotchAnchor, screen: NSScreen) -> NSRect {
        let frame = screen.frame
        let x = min(max(anchor.rect.midX - width / 2, frame.minX), frame.maxX - width)
        return NSRect(x: x, y: frame.maxY - height, width: width, height: height)
    }

    /// Restores the floating style's level, inset and size.
    private func leaveNotchStyle() {
        notchAnchor = nil
        state.notchInset = 0
        state.notchWidth = 0
        panel.level = .floating
        onWindowLevelChange?(.floating)
        panel.allowsAboveMenuBar = false
        panel.hasShadow = true
        panel.setResizable(true)
        panel.isMovable = true
        resizeHandle.isHidden = true
        let content = isCompact
            ? compactContentHeight
            : expandedHeight
        let size = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: panelWidth, height: content)).size
        let frame = panel.frame
        panel.setFrame(
            NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height),
            display: false
        )
        if let container = panel.contentView { hostingView.frame = container.bounds }
    }

    /// Notch style: the window height beyond the chat's own — the camera band
    /// above it and the swing margin below. 0 in the floating style.
    private var notchExtraHeight: CGFloat {
        notchAnchor == nil ? 0 : state.notchInset + Self.notchMargin
    }

    /// NotchOutline paths are top-down; flip them when the layer is y-up.
    private func orientedPath(_ path: CGPath, in layer: CALayer) -> CGPath {
        guard !layer.contentsAreFlipped() else { return path }
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: layer.bounds.height)
        return path.copy(using: &flip) ?? path
    }

    /// Scale about the layer's center plus a vertical offset ("rise" is toward
    /// the bottom of the screen), compensating for the (0,0) anchor point.
    private static func scaledTransform(for layer: CALayer, scale: CGFloat, rise: CGFloat, flipped: Bool) -> CATransform3D {
        let bounds = layer.bounds
        let dx = bounds.width * (1 - scale) / 2
        let dy = bounds.height * (1 - scale) / 2 + (flipped ? rise : -rise)
        var transform = CATransform3DMakeTranslation(dx, dy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return transform
    }

    private static func transformAnimation(
        from: CATransform3D,
        to: CATransform3D,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: from)
        animation.toValue = NSValue(caTransform3D: to)
        animation.duration = duration
        animation.timingFunction = timing
        return animation
    }

    /// Where the user last dragged the panel (top-left, stable across the
    /// top-anchored height changes); nil until they move it.
    private var savedTopLeft: NSPoint? {
        get {
            let stored = UserDefaults.standard.string(forKey: "panelTopLeft")
            let parts = (stored ?? "").split(separator: ",")
            guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
            return NSPoint(x: x, y: y)
        }
        set {
            guard let point = newValue else { return }
            UserDefaults.standard.set("\(point.x),\(point.y)", forKey: "panelTopLeft")
        }
    }

    /// The user's last position when they've moved the panel (validated against
    /// the current screens); otherwise slightly below the center of the screen
    /// the cursor is on (user decision 2026-07-21 — overrides the design doc's
    /// upper-center placement).
    private func position() {
        if let topLeft = savedTopLeft {
            let size = panel.frame.size
            let frame = NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height)
            let host = NSScreen.screens.first { screen in
                let intersection = frame.intersection(screen.visibleFrame)
                return intersection.width >= 120 && intersection.height >= 80
            }
            if let host {
                // Clamp first: it can shrink the panel, which moves the bottom edge.
                shrinkToFit(host)
                panel.setFrameOrigin(NSPoint(x: topLeft.x, y: topLeft.y - panel.frame.height))
                return
            }
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        shrinkToFit(screen)
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + visible.height * 0.45 - size.height / 2
        )
        panel.setFrameOrigin(origin)
    }

    /// Keeps the panel no bigger than the screen it opens on. Persisted sizes
    /// outlive the display they were chosen on (`panelWidth`/`panelExpandedHeight`
    /// are clamped only at the LOW end), and position() is satisfied by a 120×80
    /// intersection, so nothing here would shrink an oversized restore.
    ///
    /// DEFENCE IN DEPTH, not a load-bearing fix: AppKit already applies
    /// constrainFrameRect(toScreen:) to this .titled panel, and `--smoke-minsize`
    /// confirms a 9000×9000 restore comes back at screen width with this method
    /// commented out. It exists so the invariant survives a style-mask change —
    /// borderless windows are NOT constrained. Applied in memory only: the stored
    /// size is left alone so it returns intact on the big display.
    private func shrinkToFit(_ screen: NSScreen) {
        let visible = screen.visibleFrame
        let minFrame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: minContentSize)).size
        let frame = panel.frame
        let width = max(min(frame.width, visible.width), minFrame.width)
        let height = max(min(frame.height, visible.height), minFrame.height)
        guard width < frame.width - 0.5 || height < frame.height - 0.5 else { return }
        panel.setFrame(
            NSRect(x: frame.origin.x, y: frame.maxY - height, width: width, height: height),
            display: false
        )
    }

    // MARK: - Dynamic height (compact ↔ expanded)

    private func emptinessChanged(_ empty: Bool) {
        // An empty chat is sized to its content, which an expanded panel is not.
        if empty && sizeLocked {
            if notchAnchor != nil, panel.isVisible, !isHiding {
                shrinkNotchToCompact()
            } else {
                snapOutOfLarge()
            }
        }
        // `empty` is the new state: the message list may not show it yet.
        updateResizeHandle(hasMessages: !empty)
        if !empty, expandedPreferred, panel.isVisible, !isHiding, !islandAnimating {
            // The first message of a chat (or terminal mode), with the expanded
            // size chosen: grow straight to it from the compact size, or turn
            // around if the panel is still shrinking from a new chat.
            lastRestoreTick = chatStore.restoreTick
            if !isLarge { preLargeFrame = notchAnchor == nil ? expandedNormalFrame() : nil }
            isLarge = true
            resizeHandle.isHidden = true
            animateFrame(to: largeFrame(), opening: true) {}
            return
        }
        if !empty {
            // Restoring a chat from history is the 5d sequence: the popover has
            // already animated out, so the growth gets its own slower spring-like
            // curve. A first message typed into an empty chat keeps the quick one
            // — 0.32s there would read as lag, not choreography.
            let restoring = chatStore.restoreTick != lastRestoreTick
            lastRestoreTick = chatStore.restoreTick
            if notchAnchor != nil {
                // Notch style grows with the content (fitHeightChanged), from
                // the compact size it is at now — no jump to full height.
                fitIsRestore = restoring
                return
            }
            setContentHeight(
                expandedHeight,
                // Reduce Motion: height snaps to final, the transcript still fades.
                animated: !reduceMotion,
                duration: restoring ? 0.32 : 0.15,
                timing: restoring
                    ? CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                    : CAMediaTimingFunction(name: .easeOut)
            )
        }
        // When emptied (new chat), ChatView reports the compact height on next layout.
        // The minimum switches implicitly — windowWillResize reads emptiness live.
        if empty {
            notchFitHeight = nil
            fitWanted = nil
        }
    }

    // MARK: Notch style: grow with the content

    /// ChatView's request for a content height (nil = fill the maximum).
    /// Applied on the next turn of the run loop, never from inside the layout
    /// pass that reported it, and coalesced: streaming reports one per line.
    private func fitHeightChanged(_ wanted: CGFloat?) {
        guard notchAnchor != nil, !isCompact else { return }
        fitWanted = wanted
        if state.mode == .chat { chatFitWanted = wanted }
        guard !fitScheduled else { return }
        fitScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.fitScheduled = false
                self?.applyFit()
            }
        }
    }

    /// Sizes the notch panel to its content, between a small floor and the
    /// remembered maximum (`expandedHeight`): it stretches down from the notch
    /// as a reply streams in and stops at the maximum.
    private func applyFit() {
        guard notchAnchor != nil, !isCompact else { return }
        let maximum = expandedHeight
        let target = min(max(fitWanted ?? maximum, Self.notchFitMinHeight), maximum)
        notchFitHeight = target
        guard panel.isVisible, !isHiding, !islandAnimating, !userResizing, !sizeLocked else { return }
        let current = panel.contentRect(forFrameRect: panel.frame).height - notchExtraHeight
        guard abs(current - target) > 2 else { return }
        let restoring = fitIsRestore
        fitIsRestore = false
        setContentHeight(
            target,
            animated: !reduceMotion,
            duration: restoring ? 0.32 : 0.12,
            timing: restoring
                ? CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                : CAMediaTimingFunction(name: .easeOut)
        )
    }

    private func compactHeightChanged(_ height: CGFloat) {
        guard isCompact else { return }
        let clamped = max(height, compactFloor)
        lastCompactHeight = clamped
        setContentHeight(clamped, animated: panel.isVisible)
    }

    /// Resizes keeping the top edge fixed, so the panel grows downward — the
    /// pills never move and the composer rides the bottom edge (5d).
    private func setContentHeight(
        _ contentHeight: CGFloat,
        animated: Bool,
        duration: CFTimeInterval = 0.15,
        timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut)
    ) {
        guard !sizeLocked else { return }
        // Notch style: the empty camera strip sits on top of the chat's height.
        let contentHeight = contentHeight + notchExtraHeight
        // Compare with where the window is HEADED when a resize is in flight, not
        // where it is this instant: a request to return to the size it has not
        // yet left (a quick chat/terminal toggle) must still cancel the shrink.
        let currentContent = panel.contentRect(forFrameRect: heightTarget ?? panel.frame)
        guard abs(currentContent.height - contentHeight) > 1 else { return }
        var newContent = currentContent
        newContent.origin.y = currentContent.maxY - contentHeight
        newContent.size.height = contentHeight
        let newFrame = panel.frameRect(forContentRect: newContent)
        if animated {
            animateHeight(to: newFrame, duration: duration, timing: timing)
        } else {
            cancelHeightAnimation(snap: false)
            panel.setFrame(newFrame, display: panel.isVisible)
        }
    }

    // MARK: - Expanded size (⌘F)

    /// The panel grown to a large part of the screen, until it is closed or
    /// toggled back. Not a macOS full screen: just a bigger window.
    private(set) var isLarge = false
    /// The floating panel's frame before it grew, to shrink back to.
    private var preLargeFrame: NSRect?
    private var largeTimer: Timer?
    private var largeAnimationEnd: (() -> Void)?
    /// While expanded (and while the spring plays) the chat's own height
    /// reports must not resize the window.
    private var sizeLocked: Bool { isLarge || largeTimer != nil }

    /// The user's choice, kept across closes and launches until they turn it
    /// off. It only takes effect while the chat has messages (or the terminal
    /// is up): an empty chat is sized to its content and shows normal size,
    /// then grows when the first message arrives.
    ///
    /// With "separate sizes" on (Settings › General), the terminal keeps its own
    /// choice; until it has made one it follows the shared one.
    private var expandedPreferred: Bool {
        get {
            let defaults = UserDefaults.standard
            if usesTerminalSize, let own = defaults.object(forKey: Self.terminalExpandedKey) as? Bool { return own }
            return defaults.bool(forKey: Self.expandedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: usesTerminalSize ? Self.terminalExpandedKey : Self.expandedKey)
        }
    }
    static let expandedKey = "panelExpanded"
    static let terminalExpandedKey = "panelExpandedTerminal"
    static let separateSizesKey = "panelSizesSeparate"
    private var usesTerminalSize: Bool {
        state.mode == .terminal && UserDefaults.standard.bool(forKey: Self.separateSizesKey)
    }

    /// After a chat/terminal switch: grow or shrink to the size the new mode
    /// remembers. A no-op when both modes share one choice (they already agree)
    /// and for an empty chat (sized to its content: emptinessChanged owns that).
    private func reconcileLargeForMode() {
        guard panel.isVisible, !isHiding, !islandAnimating, !userResizing, !chatStore.messages.isEmpty else { return }
        let wanted = expandedPreferred
        if wanted && !isLarge {
            preLargeFrame = panel.frame
            isLarge = true
            resizeHandle.isHidden = true
            animateFrame(to: largeFrame(), opening: true) {}
        } else if !wanted && isLarge {
            // Aim at the new mode's own height now, and tell the fit logic the same,
            // so nothing is left to correct when the spring ends (no second step).
            if notchAnchor != nil {
                fitWanted = state.mode != .chat ? nil : chatFitWanted
                notchFitHeight = notchContentHeight(for: state.mode)
            }
            animateFrame(to: normalFrame(), opening: false) { [weak self] in
                guard let self else { return }
                self.isLarge = false
                self.preLargeFrame = nil
                self.updateResizeHandle()
                self.applyFit()
            }
        }
    }

    var canToggleLarge: Bool {
        panel.isVisible && !isHiding && !islandAnimating && !userResizing
    }

    /// Sets the expanded size with no animation, before the panel is shown.
    private func enterLargeInstantly() {
        guard expandedPreferred, !isLarge, !isCompact else { return }
        preLargeFrame = panel.frame
        isLarge = true
        panel.setFrame(largeFrame(), display: false)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    func toggleLarge() {
        guard canToggleLarge else { return }
        expandedPreferred.toggle()
        if !expandedPreferred {
            guard isLarge else { return }
            let target = normalFrame()
            animateFrame(to: target, opening: false) { [weak self] in
                guard let self else { return }
                self.isLarge = false
                self.preLargeFrame = nil
                self.updateResizeHandle()
                self.applyFit()
            }
        } else if !isCompact {
            // Also when toggled back on mid-shrink: it turns around from where it is.
            if !isLarge { preLargeFrame = panel.frame }
            isLarge = true
            resizeHandle.isHidden = true
            animateFrame(to: largeFrame(), opening: true) {}
        }
    }

    private var currentScreen: NSScreen {
        if let anchor = notchAnchor,
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor.rect) }) { return screen }
        return panel.screen ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// The notch style's window frame for an island body of `body` (the chat's
    /// own width, and its height below the camera strip).
    private func notchWindowFrame(body: CGSize, anchor: NotchAnchor, screen: NSScreen) -> NSRect {
        let margin = Self.notchMargin
        let size = panel.frameRect(forContentRect: NSRect(
            x: 0, y: 0,
            width: body.width + NotchOutline.shoulder * 2 + margin * 2,
            height: body.height + anchor.topInset + margin
        )).size
        return notchFrame(
            width: min(size.width, screen.frame.width),
            height: min(size.height, screen.frame.height),
            anchor: anchor, screen: screen
        )
    }

    /// Where the expanded panel goes: notch style, 60% of the screen's width
    /// and 70% of its height, hanging from the notch; floating, 85% of the
    /// usable area, centered.
    private func largeFrame() -> NSRect {
        let screen = currentScreen
        if let anchor = notchAnchor {
            let frame = screen.frame
            let margin = Self.notchMargin
            let width = max(frame.width * 0.6, panelWidth)
            let total = frame.height * 0.7
            return notchWindowFrame(
                body: CGSize(width: min(width, frame.width - NotchOutline.shoulder * 2 - margin * 2),
                             height: total - anchor.topInset - margin),
                anchor: anchor, screen: screen
            )
        }
        let visible = screen.visibleFrame
        let size = CGSize(width: max(visible.width * 0.85, Self.minWidth),
                          height: max(visible.height * 0.85, Self.expandedMinHeight))
        return NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The floating panel's expanded-state size before it grows, top-anchored
    /// where the compact panel is now: what shrinking back returns to.
    private func expandedNormalFrame() -> NSRect {
        let size = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: panelWidth, height: expandedHeight)).size
        let frame = panel.frame
        return NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    /// The size the panel has when not expanded.
    /// The notch panel's content height for `mode`: what `applyFit()` would settle
    /// on once that mode has reported. The terminal fills the maximum; the chat
    /// fits its transcript (the maximum until it has reported one).
    private func notchContentHeight(for mode: PanelMode) -> CGFloat {
        let maximum = expandedHeight
        let wanted: CGFloat? = mode != .chat ? nil : chatFitWanted
        return min(max(wanted ?? maximum, Self.notchFitMinHeight), maximum)
    }

    private func normalFrame() -> NSRect {
        if let anchor = notchAnchor {
            let content = notchContentHeight(for: state.mode)
            return notchWindowFrame(body: CGSize(width: panelWidth, height: content), anchor: anchor, screen: currentScreen)
        }
        return preLargeFrame ?? panel.frame
    }

    /// Spring the window to `target` with the notch opening's springs (a
    /// bounce growing, none shrinking). The window frame is stepped from a
    /// timer rather than animated by AppKit, because the spring overshoots.
    private func animateFrame(to target: NSRect, opening: Bool, completion: @escaping () -> Void) {
        // A new target takes over from wherever the window is now: never snap
        // the old animation to its end first (that is a visible jump), and
        // never run its completion (its state change is superseded).
        cancelLargeAnimation()
        cancelHeightAnimation(snap: false)
        let start = panel.frame
        guard !reduceMotion, panel.isVisible else {
            panel.setFrame(target, display: true)
            completion()
            return
        }
        let motion = IslandMotion.frames(from: start.size, to: target.size, opening: opening)
        let begin = CACurrentMediaTime()
        let anchor = notchAnchor
        let screen = currentScreen
        func progress(_ value: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            abs(to - from) < 0.5 ? 1 : (value - from) / (to - from)
        }
        func frame(at index: Int) -> NSRect {
            let size = motion.frames[min(index, motion.frames.count - 1)].size
            if let anchor { return notchFrame(width: size.width, height: size.height, anchor: anchor, screen: screen) }
            let pw = progress(size.width, start.width, target.width)
            let ph = progress(size.height, start.height, target.height)
            let left = start.minX + (target.minX - start.minX) * pw
            let top = start.maxY + (target.maxY - start.maxY) * ph
            return NSRect(x: left, y: top - size.height, width: size.width, height: size.height)
        }
        programmaticResizes += 1
        largeAnimationEnd = { [weak self] in
            guard let self else { return }
            self.panel.setFrame(target, display: true)
            completion()
        }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let index = Int((CACurrentMediaTime() - begin) * 120)
                if index >= motion.frames.count - 1 {
                    self.finishLargeAnimationNow()
                } else {
                    self.panel.setFrame(frame(at: index), display: true)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        largeTimer = timer
    }

    /// Ends a running spring at its destination.
    private func finishLargeAnimationNow() {
        guard let timer = largeTimer else { return }
        timer.invalidate()
        largeTimer = nil
        programmaticResizes -= 1
        let end = largeAnimationEnd
        largeAnimationEnd = nil
        end?()
    }

    /// Stops a running spring where it is; its completion does not run.
    private func cancelLargeAnimation() {
        guard let timer = largeTimer else { return }
        timer.invalidate()
        largeTimer = nil
        largeAnimationEnd = nil
        programmaticResizes -= 1
    }

    // MARK: Content-height animation

    private var heightTimer: Timer?
    private var heightTarget: NSRect?

    /// Stops the content-height animation; `snap` jumps to its end first.
    private func cancelHeightAnimation(snap: Bool) {
        guard let timer = heightTimer else { return }
        timer.invalidate()
        heightTimer = nil
        programmaticResizes -= 1
        if snap, let target = heightTarget { panel.setFrame(target, display: panel.isVisible) }
        heightTarget = nil
    }

    /// Eases the window to `target`. Stepped from a timer (not AppKit's frame
    /// animator) so a newer target retargets from the current frame at once:
    /// AppKit's animator ignored a second resize that arrived mid-animation,
    /// leaving the window at the first one's size.
    private func animateHeight(to target: NSRect, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        cancelHeightAnimation(snap: false)
        let start = panel.frame
        let begin = CACurrentMediaTime()
        var c1 = [Float](repeating: 0, count: 2), c2 = [Float](repeating: 0, count: 2)
        timing.getControlPoint(at: 1, values: &c1)
        timing.getControlPoint(at: 2, values: &c2)
        func ease(_ t: Double) -> CGFloat {
            // Solve the bezier's x(s) = t by bisection, return y(s).
            func bez(_ s: Double, _ a: Double, _ b: Double) -> Double {
                let u = 1 - s
                return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
            }
            var lo = 0.0, hi = 1.0
            for _ in 0..<24 {
                let mid = (lo + hi) / 2
                if bez(mid, Double(c1[0]), Double(c2[0])) < t { lo = mid } else { hi = mid }
            }
            return CGFloat(bez((lo + hi) / 2, Double(c1[1]), Double(c2[1])))
        }
        programmaticResizes += 1
        heightTarget = target
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = (CACurrentMediaTime() - begin) / duration
                if t >= 1 { self.cancelHeightAnimation(snap: true); return }
                let p = ease(t)
                self.panel.setFrame(NSRect(
                    x: start.minX + (target.minX - start.minX) * p,
                    y: start.minY + (target.minY - start.minY) * p,
                    width: start.width + (target.width - start.width) * p,
                    height: start.height + (target.height - start.height) * p
                ), display: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heightTimer = timer
    }

    /// Notch style, new chat while expanded: spring back to the compact island,
    /// the way it looks when opened on a new chat. The first message then grows
    /// it out again (emptinessChanged). The expanded choice is kept.
    private func shrinkNotchToCompact() {
        guard let anchor = notchAnchor, isLarge else { return }
        resizeHandle.isHidden = true
        let target = notchWindowFrame(
            body: CGSize(width: panelWidth, height: compactContentHeight),
            anchor: anchor, screen: currentScreen
        )
        animateFrame(to: target, opening: false) { [weak self] in
            guard let self else { return }
            self.isLarge = false
            self.preLargeFrame = nil
            self.updateResizeHandle()
        }
    }

    /// Back to normal size with no animation: for a close or an emptied chat.
    private func snapOutOfLarge() {
        finishLargeAnimationNow()
        cancelHeightAnimation(snap: true)
        guard isLarge else { return }
        isLarge = false
        let frame = preLargeFrame
        preLargeFrame = nil
        // Notch style places itself on every show; floating goes back to its own frame.
        if notchAnchor == nil, let frame { panel.setFrame(frame, display: false) }
        updateResizeHandle()
    }

    // MARK: - NSWindowDelegate

    /// Enforces the minimum panel size for user resizes. This is the delegate
    /// method, not contentMinSize, because the NSHostingView content view resets
    /// the window's min/max to zero during layout regardless of sizingOptions.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        var minContent = minContentSize
        minContent.height += notchExtraHeight
        let minFrame = sender.frameRect(forContentRect: NSRect(origin: .zero, size: minContent)).size
        // Notch style: the panel stays centered on the notch, so only the
        // height follows the drag.
        let width = notchAnchor == nil ? max(frameSize.width, minFrame.width) : sender.frame.width
        // Empty chat: the panel is sized to its own content (pills + capsule), so a
        // vertical drag can only open dead space under the input — and that height
        // is thrown away by the next compact height report anyway. Width stays free;
        // the user's preferred expanded height is remembered separately.
        if isCompact {
            let content = NSSize(width: 0, height: compactContentHeight + notchExtraHeight)
            let locked = sender.frameRect(forContentRect: NSRect(origin: .zero, size: content)).height
            return NSSize(width: width, height: locked)
        }
        return NSSize(width: width, height: max(frameSize.height, minFrame.height))
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !state.pinned else { return }
        // Deferred so the new key window is known: if key moved to another
        // HipShot window (file picker, settings), keep the panel; hide only when
        // focus left the app entirely (keyWindow becomes nil for an accessory app).
        // This hook stays even though applicationDidResignActive also dismisses:
        // the panel is NONACTIVATING, so panel-only use can leave the app never
        // activated — resign-active would then never fire, and this is the only
        // auto-hide the plain hotkey flow has.
        focusLeft(then: { [weak self] in
            if NSApp.keyWindow == nil {
                self?.hide()
            }
        }, onDesktopChange: { [weak self] in
            // The panel was in use when the desktop changed: take keyboard
            // focus back (it is non-activating, so it can be key while another
            // app is frontmost) so typing carries on across the switch.
            guard let self, self.panel.isVisible, !self.isHiding, NSApp.keyWindow == nil else { return }
            self.panel.makeKeyAndOrderFront(nil)
            self.state.focusBump += 1
        })
    }

    /// Runs `action` for a focus loss that is the user going elsewhere. A
    /// loss that comes with a desktop change (a swipe hands focus to whatever
    /// app is frontmost there) is not: the panel stays up, unfocused, as it
    /// would on the menu bar, and `onDesktopChange` runs instead. Waits a
    /// moment for the desktop change to be reported, since it may arrive just
    /// after the focus loss.
    func focusLeft(then action: @escaping () -> Void, onDesktopChange: (() -> Void)? = nil) {
        let lost = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusLossGrace) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.state.pinned else { return }
                guard self.lastSpaceChange < lost.addingTimeInterval(-Self.spaceChangeWindow) else {
                    // Closing on a desktop change: the loss counts as leaving.
                    if AppDefaults.closeOnDesktopChange { action() } else { onDesktopChange?() }
                    return
                }
                action()
            }
        }
    }

    // Fires for user drags (and for the top-anchored height changes, whose
    // top-left is invariant, so saving is harmless). Programmatic positioning
    // happens before the panel is visible and is excluded by the guard.
    func windowDidMove(_ notification: Notification) {
        updateBackdrop() // dragged onto another display
        // The notch style has no position of its own to remember.
        guard panel.isVisible, !isHiding, notchAnchor == nil, !sizeLocked else { return }
        let frame = panel.frame
        savedTopLeft = NSPoint(x: frame.origin.x, y: frame.maxY)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        // A live resize nobody asked the controller for, with the mouse down,
        // is the user dragging an edge.
        userLiveResize = programmaticResizes == 0 && NSEvent.pressedMouseButtons != 0
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        // Only a user's drag chooses a size (see programmaticResizes).
        guard userLiveResize else { return }
        userLiveResize = false
        // The expanded size is a mode, not the user's preferred size.
        guard !isLarge else { return }
        let content = panel.contentRect(forFrameRect: panel.frame)
        // Width persists from either state; the height only means something when
        // there are messages (the compact height is content-driven, not chosen).
        // The notch style's width is fixed and includes its shoulders, and its
        // height includes the camera strip: store the chat's own size.
        if notchAnchor == nil {
            panelWidth = content.width
        }
        if !isCompact {
            expandedHeight = content.height - notchExtraHeight
        }
    }

    /// Notch style: a drag on the top edge would pull the panel off the
    /// screen's top; put the top back on it.
    func windowDidResize(_ notification: Notification) {
        guard let anchor = notchAnchor, panel.isVisible,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor.rect) }) else { return }
        let frame = panel.frame
        let fixed = notchFrame(width: frame.width, height: frame.height, anchor: anchor, screen: screen)
        if abs(fixed.minX - frame.minX) > 0.5 || abs(fixed.minY - frame.minY) > 0.5 {
            panel.setFrameOrigin(fixed.origin)
        }
    }
}

/// The panel's content view: a flipped (top-down, like NSHostingView)
/// container around the chat, so the notch style can draw its island layer
/// behind the chat and keep a margin around it.
final class PanelContainerView: NSView {
    override var isFlipped: Bool { true }
}



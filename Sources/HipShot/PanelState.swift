import Combine
import Foundation

/// What the panel body shows: the chat, the terminal (terminal mode), or the
/// coding agents' usage (agents mode).
enum PanelMode: Equatable {
    case chat
    case terminal
    case agents
}

/// Shared UI state between the panel controller (AppKit) and the chat view (SwiftUI).
final class PanelState: ObservableObject {
    /// Always-on-top. When false, the panel hides as soon as it loses key status
    /// (i.e. you click into another app). Persisted — "keep HipShot around" is a
    /// decision made once, not re-made every session.
    @Published var pinned = PanelState.restorePin() {
        didSet { UserDefaults.standard.set(pinned, forKey: PanelState.pinKey) }
    }

    /// Terminal mode (Settings › Terminal) swaps the transcript and composer
    /// for terminal sessions. Kept for the app's lifetime only. Observers that
    /// read the state back use `modeChanged`, which fires AFTER the change
    /// lands: a @Published projection fires before it.
    @Published var mode: PanelMode = .chat {
        didSet {
            guard mode != oldValue else { return }
            if mode == .agents { modeBeforeAgents = oldValue }
            modeChanged.send(mode)
        }
    }
    let modeChanged = PassthroughSubject<PanelMode, Never>()

    /// The mode agents mode was entered from, so leaving it goes back there
    /// (terminal included) rather than always to the chat.
    private(set) var modeBeforeAgents: PanelMode = .chat

    /// The agents view's mode for leaving it: the previous mode, or the chat
    /// when that was the terminal and terminal mode has since been turned off.
    var modeAfterAgents: PanelMode {
        modeBeforeAgents == .terminal && !AppDefaults.terminalEnabled ? .chat : modeBeforeAgents
    }

    /// ⌘⇧A and the gauge button: into agents mode, or back to where it came from.
    func toggleAgents() {
        mode = mode == .agents ? modeAfterAgents : .agents
    }

    /// Agents mode: the period its cards cover (the band's left pill picks it).
    @Published var agentPeriod: AgentPeriod = .today

    /// Bumped every time the panel is shown or re-focused; the chat view observes
    /// this to move keyboard focus into the input field.
    @Published var focusBump = 0

    /// Bumped by ⌘M: ChatView opens the header's left selector (models in
    /// chat, projects in terminal mode).
    @Published var selectorRequest = 0
    /// ⌘C / ⌘E on the latest reply: ChatView runs them, since the copy
    /// feedback and the composer they fill live there.
    @Published var copyResponseRequest = 0
    @Published var editPromptRequest = 0

    /// Notch style only: height of the empty strip at the panel's top (the
    /// camera housing / menu bar). 0 means the classic floating style.
    @Published var notchInset: CGFloat = 0
    /// Notch style only: the notch's width. The panel is centered on it, and
    /// the header pills sit to either side of it.
    @Published var notchWidth: CGFloat = 0

    // MARK: - Persistence

    private static let pinKey = "panelPinned"

    private static func restorePin() -> Bool {
        if UserDefaults.standard.object(forKey: "hideOnFocusLoss") != nil,
           !UserDefaults.standard.bool(forKey: "hideOnFocusLoss") {
            return true
        }
        return UserDefaults.standard.bool(forKey: pinKey)
    }
}

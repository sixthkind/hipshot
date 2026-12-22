import Combine
import Foundation

/// What the panel body shows: the chat, or the terminal (terminal mode).
enum PanelMode: Equatable {
    case chat
    case terminal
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
        didSet { if mode != oldValue { modeChanged.send(mode) } }
    }
    let modeChanged = PassthroughSubject<PanelMode, Never>()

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

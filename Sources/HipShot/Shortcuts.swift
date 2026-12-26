import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    /// Global toggle for the chat panel. Option+Space by default; user-configurable
    /// via the recorder in Settings. Carbon-based, so no Accessibility permission needed.
    static let toggleHipShot = Self("toggleHipShot", default: .init(.space, modifiers: [.option]))
}

/// Every in-panel shortcut, each recordable in Settings → Shortcuts. They only
/// fire while the panel is key (the global toggle is the one system-wide hotkey),
/// so they are never registered with Carbon.
enum AppShortcut: String, CaseIterable, Identifiable {
    case newChat, history, pin, editor, expand, find, findNext, findPrevious, send
    case newTab, closeTab, nextProject, toggleTerminal, toggleAgents, previousTab, nextTab
    case selector
    case biggerText, smallerText
    case toggleBlur
    case copyResponse, editPrompt, retry

    var id: String { rawValue }

    var defaultShortcut: KeyboardShortcuts.Shortcut {
        let cmd: NSEvent.ModifierFlags = .command
        switch self {
        case .newChat: return .init(.n, modifiers: cmd)
        case .history: return .init(.y, modifiers: cmd)
        case .pin: return .init(.p, modifiers: cmd)
        case .editor: return .init(.d, modifiers: cmd)
        case .expand: return .init(.f, modifiers: cmd)
        // ⌘F is the expand shortcut; Find is ⇧⌘F. A Find binding the user recorded themselves is kept.
        case .find: return .init(.f, modifiers: [.command, .shift])
        case .findNext: return .init(.g, modifiers: cmd)
        case .findPrevious: return .init(.g, modifiers: [.command, .shift])
        case .send: return .init(.return, modifiers: cmd)
        case .newTab: return .init(.t, modifiers: cmd)
        case .closeTab: return .init(.w, modifiers: cmd)
        case .nextProject: return .init(.b, modifiers: cmd)
        case .toggleTerminal: return .init(.t, modifiers: [.command, .shift])
        case .toggleAgents: return .init(.a, modifiers: [.command, .shift])
        case .previousTab: return .init(.leftBracket, modifiers: cmd)
        case .nextTab: return .init(.rightBracket, modifiers: cmd)
        case .selector: return .init(.m, modifiers: cmd)
        case .biggerText: return .init(.equal, modifiers: cmd)
        case .smallerText: return .init(.minus, modifiers: cmd)
        case .toggleBlur: return .init(.b, modifiers: [.command, .shift])
        // The latest reply's action buttons. ⌘C only copies the reply when
        // nothing is selected; with a selection it is the ordinary Copy.
        case .copyResponse: return .init(.c, modifiers: cmd)
        case .editPrompt: return .init(.e, modifiers: cmd)
        case .retry: return .init(.r, modifiers: cmd)
        }
    }

    // Stored in our own defaults key, NOT through KeyboardShortcuts' names:
    // that library registers every named shortcut as a system-wide hotkey,
    // which would swallow ⌘N, ⌘T… from every app. "" means cleared.
    private var key: String { "appShortcut." + rawValue }
    static let didChange = Notification.Name("hipshot.appShortcutDidChange")

    /// Pre-fix builds named these with KeyboardShortcuts, leaving stored
    /// values that re-registered them globally on launch; drop them.
    static func removeLegacyGlobalRegistrations() {
        for item in allCases {
            UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_shortcut." + item.rawValue)
        }
    }

    var current: KeyboardShortcuts.Shortcut? {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return defaultShortcut }
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KeyboardShortcuts.Shortcut.self, from: data)
    }

    func set(_ shortcut: KeyboardShortcuts.Shortcut?) {
        let raw = shortcut.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        UserDefaults.standard.set(raw, forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func reset() {
        UserDefaults.standard.removeObject(forKey: key)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    var label: String {
        switch self {
        case .newChat: "New chat / terminal project"
        case .history: "Recent chats"
        case .pin: "Pin window on top"
        case .editor: "Expand / close editor"
        case .expand: "Expand / shrink panel"
        case .find: "Find in chat"
        case .findNext: "Next match"
        case .findPrevious: "Previous match"
        case .send: "Send message"
        case .newTab: "New terminal tab"
        case .closeTab: "Close terminal tab"
        case .nextProject: "Change projects"
        case .toggleTerminal: "Switch chat / terminal"
        case .toggleAgents: "Show / hide coding agents"
        case .previousTab: "Previous tab / chat"
        case .nextTab: "Next tab / chat"
        case .selector: "Model / project selector"
        case .biggerText: "Bigger text"
        case .smallerText: "Smaller text"
        case .toggleBlur: "Blur background on / off"
        case .copyResponse: "Copy last response (nothing selected)"
        case .editPrompt: "Edit last prompt"
        case .retry: "Retry last response"
        }
    }

    /// "⌘N", or "" when the user cleared it. For tooltips.
    var display: String { current.map(String.init(describing:)) ?? "" }

    /// "⌘N" for the built-in default, as plain text (for the reset button's tooltip).
    var defaultDisplay: String { String(describing: defaultShortcut) }

    /// The tooltip suffix: " (⌘N)", or nothing.
    var hint: String { display.isEmpty ? "" : " (\(display))" }

    /// Whether `event` is this shortcut, on exact key and modifiers.
    func matches(_ event: NSEvent) -> Bool {
        guard let current else { return false }
        if current == defaultShortcut, matchesZoomCharacter(event) { return true }
        guard let pressed = KeyboardShortcuts.Shortcut(event: event) else { return false }
        return current == pressed
    }

    /// "⌘+" is not one key: it is ⌘= or ⇧⌘= on a US keyboard, its own key on
    /// others, and another on the keypad. So the default zoom bindings match the
    /// character typed; a recorded one matches its exact key like the rest.
    private func matchesZoomCharacter(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags == .command || flags == [.command, .shift] else { return false }
        switch self {
        case .biggerText: return ["+", "="].contains(event.charactersIgnoringModifiers)
        case .smallerText: return event.charactersIgnoringModifiers == "-"
        default: return false
        }
    }

    /// The SwiftUI form, or nil when unset or not expressible.
    var swiftUI: KeyboardShortcut? {
        guard let s = current, let key = s.key else { return nil }
        let equivalent: KeyEquivalent
        switch key {
        case .return: equivalent = .return
        case .space: equivalent = .space
        case .tab: equivalent = .tab
        case .escape: equivalent = .escape
        case .delete: equivalent = .delete
        case .leftArrow: equivalent = .leftArrow
        case .rightArrow: equivalent = .rightArrow
        case .upArrow: equivalent = .upArrow
        case .downArrow: equivalent = .downArrow
        default:
            let text = String(s.description.dropFirst(s.modifiers.description.count)).lowercased()
            guard text.count == 1, let ch = text.first else { return nil }
            equivalent = KeyEquivalent(ch)
        }
        var mods: EventModifiers = []
        let f = s.modifiers
        if f.contains(.command) { mods.insert(.command) }
        if f.contains(.shift) { mods.insert(.shift) }
        if f.contains(.option) { mods.insert(.option) }
        if f.contains(.control) { mods.insert(.control) }
        return KeyboardShortcut(equivalent, modifiers: mods)
    }
}

/// Re-reads a recorded shortcut whenever one is rebound, so a rebind applies
/// to open panels without a relaunch.
private struct AppShortcutModifier: ViewModifier {
    let item: AppShortcut
    @State private var tick = 0

    func body(content: Content) -> some View {
        content
            .keyboardShortcut(item.swiftUI)
            .id(tick)
            .onReceive(NotificationCenter.default.publisher(for: AppShortcut.didChange)) { _ in
                tick &+= 1
            }
    }
}

extension View {
    /// `.keyboardShortcut` driven by the user's recorded binding.
    func keyboardShortcut(for item: AppShortcut) -> some View {
        modifier(AppShortcutModifier(item: item))
    }

    /// Invisible key equivalent for a recorded binding (see `keyCommand`).
    func keyCommand(for item: AppShortcut, action: @escaping () -> Void) -> some View {
        background {
            Button("", action: action)
                .opacity(0)
                .accessibilityHidden(true)
                .keyboardShortcut(for: item)
        }
    }
}

// MARK: - Recorder

/// Click, then press the new combination. Esc cancels, ⌫ clears. A shortcut
/// needs ⌘, ⌃ or ⌥ so typing never triggers it. Purely local: nothing is
/// registered system-wide.
struct ShortcutRecorder: View {
    let item: AppShortcut
    @State private var recording = false
    @State private var monitor: Any?
    @State private var tick = 0

    var body: some View {
        HStack(spacing: 6) {
            Text(item.label)
            Spacer(minLength: 8)
            Button {
                recording ? stop() : start()
            } label: {
                Text(recording ? "Press shortcut…" : (item.display.isEmpty ? "Not set" : item.display))
                    .frame(minWidth: 96)
                    .foregroundStyle(recording || item.display.isEmpty ? .secondary : .primary)
            }
            .id(tick)
            Button {
                stop()
                item.reset()
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.borderless)
            .help("Restore default (" + item.defaultDisplay + ")")
            .disabled(item.current == item.defaultShortcut)
        }
        .onReceive(NotificationCenter.default.publisher(for: AppShortcut.didChange)) { _ in tick &+= 1 }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 53: stop() // Esc
            case 51, 117: item.set(nil); stop() // ⌫ / ⌦
            default:
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                guard !mods.isEmpty, let shortcut = KeyboardShortcuts.Shortcut(event: event) else {
                    NSSound.beep()
                    return nil
                }
                item.set(shortcut)
                stop()
            }
            return nil
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

import AppKit
import SwiftUI

/// The popup window. `.nonactivatingPanel` is the load-bearing style: the panel can
/// take keyboard focus without activating HipShot, so the previously active app stays
/// active and regains typing focus the instant the panel closes.
final class FloatingPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onAttachablePaste: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        // Stationary: a desktop change (three-finger swipe) must not sweep the
        // panel along; with OverlaySpace it stays put like the menu bar.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        // Dragging is confined to the top pill strip (WindowDragStrip in
        // ChatView) — whole-background dragging stole drags that should start
        // text selections in the transcript.
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        // The SwiftUI content draws its own rounded glass shell; the window itself
        // is a clear canvas (the system shadow follows the drawn shape).
        isOpaque = false
        backgroundColor = .clear
        // The controller hand-animates show/hide (fade + rise); the system
        // animation would double up.
        animationBehavior = .none
        isReleasedWhenClosed = false

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    /// Notch style: the panel's top edge sits at the very top of the screen,
    /// over the menu bar. AppKit pushes titled windows below the menu bar
    /// unless this skips the constraint.
    var allowsAboveMenuBar = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowsAboveMenuBar ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    /// Turns edge resizing on or off. Changing the style mask can rebuild the
    /// hidden titlebar, so the traffic lights are hidden again after it.
    func setResizable(_ resizable: Bool) {
        guard styleMask.contains(.resizable) != resizable else { return }
        if resizable { styleMask.insert(.resizable) } else { styleMask.remove(.resizable) }
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    /// Off in terminal mode: ⌘V there pastes into the terminal, whatever is on
    /// the pasteboard.
    var attachablePasteEnabled = true

    /// ⌘T, ⇧⌘T and the previous/next pair (⌘[ ⌘] and ⌥⌘← ⌥⌘→), matched on
    /// EXACT modifiers here rather than as SwiftUI shortcuts: SwiftUI fired
    /// ⇧⌘T's button for a plain ⌘T. Returns whether the shortcut was used.
    var onShortcut: ((PanelShortcut) -> Bool)?
    enum PanelShortcut { case newTab, toggleMode, toggleAgents, previous, next, toggleLarge, nextProject, openSelector, closeTab, copyResponse, editPrompt, retry, biggerText, smallerText, toggleBlur }

    static func shortcut(for event: NSEvent) -> PanelShortcut? {
        // Only the four real modifiers: arrow-key events also carry .function
        // and .numericPad, which an exact match on the full mask would reject.
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // Recorded bindings (Settings → Shortcuts), matched on exact key and
        // modifiers — "[" / "]" sit elsewhere on other layouts, so keys, not
        // characters.
        if AppShortcut.expand.matches(event) { return .toggleLarge }
        if AppShortcut.newTab.matches(event) { return .newTab }
        if AppShortcut.closeTab.matches(event) { return .closeTab }
        if AppShortcut.toggleTerminal.matches(event) { return .toggleMode }
        if AppShortcut.toggleAgents.matches(event) { return .toggleAgents }
        if AppShortcut.previousTab.matches(event) { return .previous }
        if AppShortcut.nextTab.matches(event) { return .next }
        // Terminal mode only; the handler declines it in chat.
        if AppShortcut.nextProject.matches(event) { return .nextProject }
        if AppShortcut.selector.matches(event) { return .openSelector }
        if AppShortcut.biggerText.matches(event) { return .biggerText }
        if AppShortcut.smallerText.matches(event) { return .smallerText }
        if AppShortcut.toggleBlur.matches(event) { return .toggleBlur }
        // Chat only; the handler declines them in terminal mode, where the
        // keys belong to the shell (⌘C copies the terminal's selection).
        if AppShortcut.copyResponse.matches(event) { return .copyResponse }
        if AppShortcut.editPrompt.matches(event) { return .editPrompt }
        if AppShortcut.retry.matches(event) { return .retry }
        // ⌥⌘← / ⌥⌘→ stay as fixed alternates for previous / next.
        if flags == [.command, .option] {
            if event.keyCode == 123 { return .previous } // ←
            if event.keyCode == 124 { return .next }     // →
        }
        return nil
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// ⌘V with files or a raw image on the pasteboard becomes an attachment.
    /// Must run here, before the Edit menu's Paste equivalent fires — otherwise
    /// `paste:` would insert file paths as text into the field editor.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onShortcut, let shortcut = Self.shortcut(for: event), onShortcut(shortcut) { return true }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           attachablePasteEnabled,
           let onAttachablePaste,
           Self.pasteboardHasAttachable(NSPasteboard.general) {
            onAttachablePaste()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func pasteboardHasAttachable(_ pasteboard: NSPasteboard) -> Bool {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return true
        }
        return pasteboard.string(forType: .string) == nil
            && pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }
}

/// Transparent surface that drags the window — placed behind the top pill row,
/// the only draggable region of the panel.
final class WindowDragView: NSView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    /// The strip overlays the transcript; forward scroll events so two-finger
    /// scrolling keeps working when the cursor is over it.
    override func scrollWheel(with event: NSEvent) {
        if let scrollView = Self.findScrollView(window?.contentView) {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private static func findScrollView(_ view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews {
            if let found = findScrollView(sub) { return found }
        }
        return nil
    }
}

struct WindowDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ view: WindowDragView, context: Context) {}
}

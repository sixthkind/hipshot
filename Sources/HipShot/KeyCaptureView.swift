import AppKit
import SwiftUI

/// Arrow / return / escape handling inside a popover. A popover is its own
/// window, so these keys are captured there rather than by the panel.
///
/// Two users:
/// - The model switcher: its filter field (KeyRoutingTextField) owns the
///   keyboard from open, so this view is only a fallback that Tab can reach.
///   It must not claim focus (it used to race the filter for it).
/// - The terminal project switcher: nothing else takes the keys, so it claims
///   focus on appearance (`claimsFocus`), and again whenever `focusBump`
///   changes (after a rename field gives the keyboard back).
struct KeyCaptureView: NSViewRepresentable {
    enum Key { case up, down, left, right, `return`, escape }

    var claimsFocus = false
    var focusBump = 0
    var onKey: (Key) -> Bool

    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.onKey = onKey
        view.claimsFocus = claimsFocus
        context.coordinator.lastBump = focusBump
        return view
    }

    func updateNSView(_ view: CaptureView, context: Context) {
        view.onKey = onKey
        if context.coordinator.lastBump != focusBump {
            context.coordinator.lastBump = focusBump
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var lastBump = 0 }

    final class CaptureView: NSView {
        var onKey: ((Key) -> Bool)?
        var claimsFocus = false

        override var acceptsFirstResponder: Bool { true }

        /// Async, never from inside `viewDidMoveToWindow` itself: AppKit is
        /// still installing the view hierarchy then (see AutoFocusingTextField).
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard claimsFocus, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }

        override func keyDown(with event: NSEvent) {
            let key: Key?
            switch event.keyCode {
            case 126: key = .up
            case 125: key = .down
            case 123: key = .left
            case 124: key = .right
            case 36, 76: key = .return
            case 53: key = .escape
            default: key = nil
            }
            if let key, onKey?(key) == true { return }
            super.keyDown(with: event)
        }
    }
}

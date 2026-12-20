import AppKit
import os

/// A window-server Space of HipShot's own, for windows that must not move when
/// the desktop does.
///
/// A window with `.canJoinAllSpaces` still belongs to the desktops: a
/// three-finger swipe slides it away with the old desktop's wallpaper and
/// back. A window that belongs to a private Space and to no desktop is not
/// touched by a desktop change, like the menu bar and the notch itself.
///
/// This uses private window-server calls, resolved by name at runtime. If any
/// is missing (a future macOS), `shared` is nil and windows keep the normal
/// behaviour. A Space is never destroyed with a window still in it: a window
/// whose only Space is gone belongs to none and never shows again.
///
/// Sleep: the Space is shown once, at creation, and the window server does not
/// remember that across a display going away (lid closed overnight). After such
/// a wake the panel was "visible" inside a hidden Space — the hotkey and menu bar
/// did nothing until a relaunch. So the Space is re-shown on every wake and
/// screen change and before every show (`refresh`, `prepareToShow`), and a show
/// that still draws nothing moves the windows into a brand-new Space
/// (`verifyShown` → `recover`).
@MainActor
final class OverlaySpace {
    private typealias Connection = UInt32
    private typealias CreateFunction = @convention(c) (Connection, Int32, CFDictionary?) -> UInt64
    private typealias SpacesFunction = @convention(c) (Connection, CFArray) -> Int32
    private typealias WindowsFunction = @convention(c) (Connection, CFArray, CFArray) -> Void
    private typealias DestroyFunction = @convention(c) (Connection, UInt64) -> Void

    static let shared: OverlaySpace? = OverlaySpace()
    static let log = Logger(subsystem: "com.sixthkind.hipshot", category: "overlay-space")

    private let connection: Connection
    private(set) var space: UInt64
    private let create: CreateFunction
    private let show: SpacesFunction
    private let addWindows: WindowsFunction
    // Only `recover` needs these; without them it is skipped, nothing else.
    private let removeWindows: WindowsFunction?
    private let destroy: DestroyFunction?

    private final class WeakWindow {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }
    /// Keyed by window number. Weak: the Space must not keep windows alive.
    private var windows: [Int: WeakWindow] = [:]
    private var observers: [NSObjectProtocol] = []
    /// While the displays sleep nothing is drawn, so "not visible" means nothing.
    private var screensAsleep = false
    /// Smoke harness only: off disables `prepareToShow` and `verifyShown`, to
    /// reproduce the broken state; the count says whether `verifyShown` had to act.
    var selfHealEnabled = true
    private(set) var healCount = 0

    private init?() {
        func symbol(_ name: String) -> UnsafeMutableRawPointer? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, name)
        }
        guard let main = symbol("CGSMainConnectionID"),
              let create = symbol("CGSSpaceCreate"),
              let show = symbol("CGSShowSpaces"),
              let add = symbol("CGSAddWindowsToSpaces") else { return nil }
        let connection = unsafeBitCast(main, to: (@convention(c) () -> Connection).self)()
        guard connection != 0 else { return nil }
        let createFunction = unsafeBitCast(create, to: CreateFunction.self)
        // Any flag value but 1 makes Finder draw the desktop icons in the Space.
        let space = createFunction(connection, 1, nil)
        guard space != 0 else { return nil }
        let showFunction = unsafeBitCast(show, to: SpacesFunction.self)
        _ = showFunction(connection, [NSNumber(value: space)] as CFArray)
        self.connection = connection
        self.space = space
        self.create = createFunction
        self.show = showFunction
        self.addWindows = unsafeBitCast(add, to: WindowsFunction.self)
        self.removeWindows = symbol("CGSRemoveWindowsFromSpaces").map { unsafeBitCast($0, to: WindowsFunction.self) }
        self.destroy = symbol("CGSSpaceDestroy").map { unsafeBitCast($0, to: DestroyFunction.self) }
        observeWake()
    }

    private func observeWake() {
        let workspace = NSWorkspace.shared.notificationCenter
        let refreshOn: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidWakeNotification),
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
        ]
        for (center, name) in refreshOn {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    if note.name == NSWorkspace.screensDidWakeNotification { self?.screensAsleep = false }
                    self?.refresh(reason: note.name.rawValue)
                }
            })
        }
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensAsleep = true }
        })
    }

    /// Moves a window into the Space. Call it before the window is first
    /// ordered in: one already on screen stays on its desktop as well and
    /// still slides with it. Ordering out and in again keeps it here.
    func add(_ window: NSWindow) {
        guard window.windowNumber > 0, windows[window.windowNumber] == nil else { return }
        windows[window.windowNumber] = WeakWindow(window)
        addWindows(connection, [NSNumber(value: window.windowNumber)] as CFArray,
                   [NSNumber(value: space)] as CFArray)
    }

    /// Window numbers of the tracked windows that still exist.
    private var liveWindowNumbers: [NSNumber] {
        windows = windows.filter { $0.value.window != nil }
        return windows.keys.map { NSNumber(value: $0) }
    }

    /// Shows the Space again and puts every tracked window back in it. Cheap
    /// and idempotent: run on every wake and display change.
    func refresh(reason: String) {
        _ = show(connection, [NSNumber(value: space)] as CFArray)
        let numbers = liveWindowNumbers
        if !numbers.isEmpty {
            addWindows(connection, numbers as CFArray, [NSNumber(value: space)] as CFArray)
        }
        Self.log.debug("refresh (\(reason, privacy: .public)): space \(self.space), \(numbers.count) windows")
    }

    /// Called right before a window of the Space is ordered in. Checking only
    /// afterwards loses a race: a panel in a hidden Space cannot stay key, and
    /// the focus-loss auto-hide (0.25s) orders it out before a check could
    /// see it. So every show first makes sure the Space is shown.
    func prepareToShow() {
        guard selfHealEnabled else { return }
        refresh(reason: "show")
    }

    /// Last resort when a refreshed Space still draws nothing: a new Space,
    /// the windows moved into it, and only then the old, now-empty one
    /// destroyed. Returns false (changing nothing) if it cannot.
    @discardableResult
    func recover() -> Bool {
        guard let removeWindows, let destroy else {
            Self.log.error("recover: window-server calls missing, skipped")
            return false
        }
        let fresh = create(connection, 1, nil)
        guard fresh != 0 else {
            Self.log.error("recover: could not create a Space")
            return false
        }
        _ = show(connection, [NSNumber(value: fresh)] as CFArray)
        let numbers = liveWindowNumbers as CFArray
        addWindows(connection, numbers, [NSNumber(value: fresh)] as CFArray)
        let old = space
        removeWindows(connection, numbers, [NSNumber(value: old)] as CFArray)
        destroy(connection, old)
        space = fresh
        Self.log.notice("recover: moved \(self.windows.count) windows from space \(old) to \(fresh)")
        return true
    }

    /// A moment after `window` was ordered in, checks that it is really on
    /// screen; if not, refreshes the Space, then recovers into a new one.
    /// `stillWanted` is re-asked before each step so a panel the user closed
    /// in the meantime is left alone. `completion` gets the final verdict.
    func verifyShown(_ window: NSWindow, delay: TimeInterval = 0.35,
                     stillWanted: @escaping () -> Bool,
                     completion: ((Bool) -> Void)? = nil) {
        func isDrawn() -> Bool { window.occlusionState.contains(.visible) }
        func later(_ body: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        func shouldCheck() -> Bool { window.isVisible && stillWanted() && !screensAsleep }

        later { [weak self] in
            guard let self, self.selfHealEnabled, shouldCheck(), !isDrawn() else { completion?(true); return }
            self.healCount += 1
            Self.log.error("panel ordered in but not on screen; refreshing space \(self.space)")
            self.refresh(reason: "self-heal")
            window.orderFrontRegardless()
            later {
                guard shouldCheck(), !isDrawn() else { completion?(true); return }
                Self.log.error("still not on screen after refresh; recovering")
                self.recover()
                window.orderFrontRegardless()
                later {
                    let drawn = !shouldCheck() || isDrawn()
                    if !drawn { Self.log.fault("panel still not on screen after recover") }
                    completion?(drawn)
                }
            }
        }
    }

    /// Smoke-test hook: hides the Space the way a lid-closed night does.
    func hideForTesting() -> Bool {
        guard let hide = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSHideSpaces") else { return false }
        _ = unsafeBitCast(hide, to: SpacesFunction.self)(connection, [NSNumber(value: space)] as CFArray)
        return true
    }

    /// The window server's answer for a window: the Spaces it belongs to
    /// (`mask` 0x7 lists desktops, 0xF adds Spaces like this one).
    static func spaces(of window: NSWindow, mask: Int32) -> Set<UInt64> {
        typealias ConnectionFunction = @convention(c) () -> Connection
        typealias CopyFunction = @convention(c) (Connection, Int32, CFArray) -> Unmanaged<CFArray>?
        guard let main = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID"),
              let copy = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopySpacesForWindows") else { return [] }
        let connection = unsafeBitCast(main, to: ConnectionFunction.self)()
        let result = unsafeBitCast(copy, to: CopyFunction.self)(
            connection, mask, [NSNumber(value: window.windowNumber)] as CFArray
        )?.takeRetainedValue() as? [NSNumber]
        return Set(result?.map(\.uint64Value) ?? [])
    }
}

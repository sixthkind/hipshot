import AppKit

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
/// behaviour. The Space lives as long as the process: a window whose only
/// Space has been destroyed would belong to none and never show again, so it
/// is never torn down underneath one.
@MainActor
final class OverlaySpace {
    private typealias Connection = UInt32
    private typealias CreateFunction = @convention(c) (Connection, Int32, CFDictionary?) -> UInt64
    private typealias SpacesFunction = @convention(c) (Connection, CFArray) -> Int32
    private typealias WindowsFunction = @convention(c) (Connection, CFArray, CFArray) -> Void

    static let shared: OverlaySpace? = OverlaySpace()

    private let connection: Connection
    private let space: UInt64
    private let addWindows: WindowsFunction
    private var windows = Set<Int>()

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
        // Any flag value but 1 makes Finder draw the desktop icons in the Space.
        let space = unsafeBitCast(create, to: CreateFunction.self)(connection, 1, nil)
        guard space != 0 else { return nil }
        _ = unsafeBitCast(show, to: SpacesFunction.self)(connection, [NSNumber(value: space)] as CFArray)
        self.connection = connection
        self.space = space
        self.addWindows = unsafeBitCast(add, to: WindowsFunction.self)
    }

    /// Moves a window into the Space. Call it before the window is first
    /// ordered in: one already on screen stays on its desktop as well and
    /// still slides with it. Ordering out and in again keeps it here.
    func add(_ window: NSWindow) {
        guard window.windowNumber > 0, windows.insert(window.windowNumber).inserted else { return }
        addWindows(connection, [NSNumber(value: window.windowNumber)] as CFArray,
                   [NSNumber(value: space)] as CFArray)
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

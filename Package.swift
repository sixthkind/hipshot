// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "HipShot",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Pinned below 1.16.0: later versions contain #Preview macros, which fail to
        // compile with Command Line Tools alone (the previews plugin ships only in Xcode).
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "1.15.0"),
        .package(url: "https://github.com/CoreOffice/CoreXLSX", from: "0.14.0"),
        .package(url: "https://github.com/JohnSundell/Splash", from: "0.16.0"),
        .package(url: "https://github.com/mgriebling/SwiftMath", from: "1.7.0"),
        // Terminal emulation (MIT) for terminal mode.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.21.0"),
    ],
    targets: [
        .executableTarget(
            name: "HipShot",
            dependencies: ["KeyboardShortcuts", "CoreXLSX", "Splash", "SwiftMath", "SwiftTerm", "HipShotBundleShim"],
            path: "Sources/HipShot"
        ),
        // Objective-C: the Bundle.module redirect for the assembled .app (see the .m).
        .target(name: "HipShotBundleShim", path: "Sources/HipShotBundleShim"),
    ]
)

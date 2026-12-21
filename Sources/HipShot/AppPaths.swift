import Foundation

enum AppPaths {
    /// Folder name under ~/Library/Application Support. The dev build (bundle id
    /// ending in ".dev", see scripts/build.sh --dev) gets its own folder so it
    /// never shares or races on the installed app's keys and chats.
    static let supportFolderName: String =
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "HipShot Dev" : "HipShot"
}

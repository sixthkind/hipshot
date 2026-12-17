import Foundation

/// One-time migration from the Omni era. The rename to HipShot changed three
/// things at once — the bundle ID (com.sixthkind.omni → com.sixthkind.hipshot),
/// the Application Support directory (Omni → HipShot) and the KeyboardShortcuts
/// name (toggleOmni → toggleHipShot) — and each change silently orphans data the
/// new app still needs: settings (UserDefaults.standard is keyed by bundle ID,
/// so every pre-rename preference vanished), conversations and secrets.json
/// (both live under the data directory), and the global hotkey
/// (KeyboardShortcuts persists under "KeyboardShortcuts_<name>"). This runs
/// once at launch and stitches the old state onto the new identity. It never
/// deletes: the worst outcome of any step is a copied key or a renamed
/// directory, both of which are recoverable.
enum BrandMigration {
    static let legacyAppID = "com.sixthkind.omni"
    static let migratedFlagKey = "brandMigratedToHipShot"

    // KeyboardShortcuts persists under its userDefaultsPrefix ("KeyboardShortcuts_")
    // + the shortcut name, and the name changed with the app — so the stored key
    // has to be renamed too, or the user's chosen hotkey resets to the default.
    private static let legacyHotkeyKey = "KeyboardShortcuts_toggleOmni"
    private static let hotkeyKey = "KeyboardShortcuts_toggleHipShot"

    /// The production entry point: real domain, real directories, once.
    static func migrate() {
        _ = migrate(appSupportRoot: nil, legacyAppID: legacyAppID, defaults: .standard, force: false)
    }

    /// Copies the pre-rename state onto the new identity. Every parameter is
    /// injectable so the smoke harness can drive the whole flow against a
    /// throwaway domain and temp directory — the real ones must never be
    /// touched by a test. Returns the actions taken, for the harness to assert
    /// on and for a debug launch to read.
    @discardableResult
    static func migrate(
        appSupportRoot: URL? = nil,
        legacyAppID: String = BrandMigration.legacyAppID,
        defaults: UserDefaults = .standard,
        force: Bool = false
    ) -> [String] {
        // Idempotence gate: once the flag is set there is nothing left to do,
        // and re-running would race whatever the user has changed since.
        if defaults.bool(forKey: migratedFlagKey), !force { return [] }
        var actions: [String] = []

        // 1. Old defaults domain. The bundle-ID change means UserDefaults
        // .standard now reads a different plist file; CFPreferences can still
        // address the old domain explicitly. Copy key by key and never
        // overwrite — anything the new app has already written wins.
        if let keys = CFPreferencesCopyKeyList(
            legacyAppID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) as? [String] {
            var copied = 0
            for key in keys {
                guard let value = plistValue(for: key, appID: legacyAppID),
                      defaults.object(forKey: key) == nil else { continue }
                defaults.set(value, forKey: key)
                copied += 1
            }
            if copied > 0 {
                actions.append("copied \(copied) default\(copied == 1 ? "" : "s") from \(legacyAppID)")
            }
        }

        // 2. Hotkey rename. The copy above brought the shortcut over under its
        // OLD key; move it to the new one (only when the new one is unset, so a
        // shortcut recorded after the rename is never clobbered).
        if defaults.object(forKey: hotkeyKey) == nil,
           let shortcut = defaults.object(forKey: legacyHotkeyKey) {
            defaults.set(shortcut, forKey: hotkeyKey)
            defaults.removeObject(forKey: legacyHotkeyKey)
            actions.append("renamed \(legacyHotkeyKey) → \(hotkeyKey)")
        }

        // 3. Data directory. conversations/ and secrets.json moved with the
        // name, so a post-rename install looks like a fresh one. When only
        // Omni/ exists, moveItem is an atomic same-volume rename. When BOTH
        // exist (an earlier HipShot run created the directory before migration,
        // or the user ran both builds), merge the missing legacy contents in
        // WITHOUT overwriting anything already in HipShot/ and leave Omni/ in
        // place — no data from either side is ever deleted or clobbered.
        let root = appSupportRoot
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldDir = root.appendingPathComponent("Omni", isDirectory: true)
        let newDir = root.appendingPathComponent("HipShot", isDirectory: true)
        let files = FileManager.default
        let oldExists = files.fileExists(atPath: oldDir.path)
        let newExists = files.fileExists(atPath: newDir.path)
        if oldExists, !newExists {
            do {
                try files.moveItem(at: oldDir, to: newDir)
                actions.append("moved \(oldDir.path) → \(newDir.path)")
            } catch {
                actions.append("could not move \(oldDir.path): \(error.localizedDescription)")
            }
        } else if oldExists, newExists {
            let merged = mergeLegacyContents(from: oldDir, into: newDir)
            if merged.files > 0 || merged.secrets > 0 {
                var parts: [String] = []
                if merged.files > 0 { parts.append("\(merged.files) file\(merged.files == 1 ? "" : "s")") }
                if merged.secrets > 0 { parts.append("\(merged.secrets) secret\(merged.secrets == 1 ? "" : "s")") }
                actions.append("merged missing \(parts.joined(separator: " and ")) from \(oldDir.lastPathComponent)/ into \(newDir.lastPathComponent)/")
            } else {
                actions.append("kept both \(oldDir.lastPathComponent)/ and \(newDir.lastPathComponent)/ — nothing new to merge")
            }
        }
        // Old directory absent: fresh install or already moved — nothing to do.

        defaults.set(true, forKey: migratedFlagKey)
        return actions
    }

    /// Additive, collision-safe merge for the both-directories-present case.
    /// Copies files/subdirectories that are missing from `newDir`; for
    /// `secrets.json` merges the two JSON dictionaries so every account already
    /// configured in HipShot wins and missing legacy accounts (API keys, OAuth
    /// tokens, search keys) are carried over. Never overwrites or deletes
    /// anything; returns how many files/secrets were added.
    private static func mergeLegacyContents(
        from oldDir: URL, into newDir: URL
    ) -> (files: Int, secrets: Int) {
        let files = FileManager.default
        var addedFiles = 0
        var addedSecrets = 0

        func mergeDirectory(_ source: URL, _ destination: URL) {
            let items = (try? files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
            var isDir: ObjCBool = false
            files.fileExists(atPath: destination.path, isDirectory: &isDir)
            if !isDir.boolValue {
                try? files.createDirectory(at: destination, withIntermediateDirectories: true)
            }
            for item in items {
                let dest = destination.appendingPathComponent(item.lastPathComponent)
                var itemIsDir: ObjCBool = false
                files.fileExists(atPath: item.path, isDirectory: &itemIsDir)
                if itemIsDir.boolValue {
                    mergeDirectory(item, dest)
                } else if item.lastPathComponent == "secrets.json" {
                    if files.fileExists(atPath: dest.path) {
                        let added = mergeSecrets(from: item, into: dest)
                        addedSecrets += added
                        if added > 0 {
                            try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
                        }
                    } else if (try? files.copyItem(at: item, to: dest)) != nil {
                        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
                        addedFiles += 1
                    }
                } else if !files.fileExists(atPath: dest.path) {
                    if (try? files.copyItem(at: item, to: dest)) != nil {
                        addedFiles += 1
                    }
                }
            }
        }

        mergeDirectory(oldDir, newDir)
        return (addedFiles, addedSecrets)
    }

    /// Adds accounts from the legacy secrets file that the new file does not
    /// already contain. Existing accounts are never overwritten.
    private static func mergeSecrets(from oldFile: URL, into newFile: URL) -> Int {
        guard let oldData = try? Data(contentsOf: oldFile),
              let oldSecrets = try? JSONDecoder().decode([String: String].self, from: oldData),
              var newSecrets = try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: newFile))
        else { return 0 }
        var added = 0
        for (account, value) in oldSecrets where newSecrets[account] == nil {
            newSecrets[account] = value
            added += 1
        }
        guard added > 0 else { return 0 }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(newSecrets) else { return 0 }
        let temp = newFile.deletingLastPathComponent()
            .appendingPathComponent("secrets-\(UUID().uuidString).tmp")
        guard (try? data.write(to: temp, options: [.atomic])) != nil,
              (try? FileManager.default.setAttributes(
                  [.posixPermissions: 0o600], ofItemAtPath: temp.path
              )) != nil else {
            try? FileManager.default.removeItem(at: temp)
            return 0
        }
        do {
            _ = try FileManager.default.replaceItemAt(newFile, withItemAt: temp)
            return added
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return 0
        }
    }

    /// CFPreferencesCopyValue is declared to return a CFPropertyList, but
    /// UserDefaults traps at runtime on anything outside the plist value types,
    /// so bridge through the concrete class before handing the value over.
    private static func plistValue(for key: String, appID: String) -> Any? {
        guard let raw = CFPreferencesCopyValue(
            key as CFString, appID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) else { return nil }
        switch raw {
        case let number as NSNumber: return number
        case let string as NSString: return string
        case let data as NSData: return data
        case let array as NSArray: return array
        case let dictionary as NSDictionary: return dictionary
        default: return nil
        }
    }
}

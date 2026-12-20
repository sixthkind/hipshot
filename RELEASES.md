# Releasing HipShot

Releases are a DMG on GitHub Releases, signed with a self-signed certificate. They are not notarized (that needs a paid Apple Developer account), so the README's Install section tells people how to get past the first-launch warning. Apple Silicon only: `scripts/build.sh` produces the architecture of the Mac it runs on.

## One-time setup: the signing certificate

macOS ties folder permissions (Desktop, Documents, Downloads, …) to an app's code identity. An ad-hoc signature's identity is the binary's hash, so every new build counts as a different app: the terminal asks for folder access again after each rebuild and each update, and stale copies of the app make it ask again and again. A self-signed certificate gives every build the same identity (`identifier "com.sixthkind.hipshot" and certificate leaf = H"…"`), so a permission granted once stays granted.

1. Open **Keychain Access**, then choose **Keychain Access › Certificate Assistant › Create a Certificate…**
2. Name: `HipShot Self-Signed` (exactly: `scripts/build.sh` looks for this name). Identity Type: **Self Signed Root**. Certificate Type: **Code Signing**. Click Create.
3. **Back it up.** Right-click the certificate in the login keychain, choose Export, and save a password-protected `.p12` somewhere safe (not in this repo). If the key is lost, the next release has a new identity and every user is asked for folder access once more.

That's all. `scripts/build.sh` and `scripts/release-adhoc.sh` find the certificate by name and use it; without it they fall back to ad-hoc signing with a warning. Check a build with `codesign -d -r- dist/HipShot.app`: the requirement should name the certificate, not a `cdhash`. Gatekeeper still treats the app as from an unidentified developer, so the first-launch step in the README is unchanged.

On another Mac, import the `.p12` (double-click it) instead of creating a new certificate.

## Installing a build on your own Mac

Run `./scripts/build.sh && ./scripts/install.sh`. The install script quits HipShot, replaces `/Applications/HipShot.app` in place and relaunches it. Don't replace the app by dragging it in with Finder: Finder moves the old copy to the Trash under a timestamped name ("HipShot 9.59.48 PM"), macOS keeps a record of it that can't be removed while it's in the Trash, and those stale records make the terminal ask for folder access over and over.

## Testing a fresh install

To see HipShot the way a new user does (first-run greeting, no providers, no chats, the first folder prompt), take your own data out of the way and put it back afterwards:

```sh
./scripts/backup-and-uninstall.sh   # backs up chats, API keys and settings, then removes every trace
./scripts/build.sh && ./scripts/install.sh  # or install from the DMG
# ...test...
./scripts/restore.sh                # puts the newest backup back (saves the test data first)
```

`./scripts/uninstall.sh` removes everything without a backup; `--dry-run` lists what would go, and `--yes` skips the question. What gets removed: the app, `~/Library/Application Support/HipShot` (chats, `secrets.json`, the Codex sandbox), the `com.sixthkind.hipshot` settings, its caches and HTTP storage, dropped-file temp copies, the launch-at-login entry, folder permissions and the LaunchServices registration. The signing certificate stays. Backups live in `~/HipShot-backups/<timestamp>/` and hold your API keys in plain text, so keep that folder private. "Launch at login" isn't part of a backup (macOS keeps it); turn it back on in Settings after a restore.

## Checklist

1. **Bump the version.** Run `./scripts/bump-version.sh <version>` (for example `./scripts/bump-version.sh 0.2.2`; add `--dry-run` to preview). It sets `CFBundleShortVersionString` in `Resources/Info.plist`, adds 1 to the `CFBundleVersion` build number, and updates the "Version x.y.z" line in the README's Status section. It refuses a version that isn't newer or whose `v` tag already exists. Don't edit the plist with `PlistBuddy -c Set` or `plutil -replace`: they rewrite the whole file and delete its comments.
2. **Smoke-test.** Run a few harnesses one at a time (see [CONTRIBUTING.md](CONTRIBUTING.md)): at least `--smoke-typing`, `--smoke-minsize` and `--smoke-update` after `./scripts/build.sh debug`.
3. **Build the release.** Run `./scripts/release-adhoc.sh`. It builds with a neutral scratch path (so no home directory is embedded in the binary), checks the signature and prints its designated requirement (it warns if the build came out ad-hoc), packages the DMG and prints the SHA-256. Output: `dist/HipShot-<version>.dmg` and `dist/HipShot-<version>.dmg.sha256`.
4. **Try the DMG like a stranger would.** Open it, drag the app out, and confirm it launches after the first-launch step in the README. Optionally add a quarantine flag first to see the real warning: `xattr -w com.apple.quarantine "0081;00000000;Safari;" /Applications/HipShot.app`.
5. **Commit and tag.** Commit the version bump, then tag it `v<version>` (for example `v0.2.1`).
6. **Publish** (this is the public step). Create a GitHub release for that tag and upload **both** the `.dmg` and the `.sha256`. With the GitHub CLI:

   ```sh
   gh release create v<version> dist/HipShot-<version>.dmg dist/HipShot-<version>.dmg.sha256 \
       --title "HipShot <version>" --notes-file notes.md
   ```

   Or use the Releases page in the web UI. Paste the SHA-256 into the release notes too.

## The tag name matters

The in-app update checker (`Sources/HipShot/UpdateChecker.swift`) asks GitHub for the latest release of `sixthkind/hipshot`, strips the leading `v` from its tag, and compares the result to the app's own `CFBundleShortVersionString`. If the tag does not match the version inside the app you published, users are told to update to a build they already have, or are never told about a real update. Always use `v` + the plist version.

## Notarized builds

If you ever get a paid Developer ID, `./scripts/release.sh` does the notarized version of all this. Override the identity and notarytool profile defaults at the top of the script (they are the original author's) with `HIPSHOT_SIGN_IDENTITY` and `HIPSHOT_NOTARY_PROFILE`. A notarized DMG opens without the first-launch warning, and the README's Install section could then drop the Open Anyway steps.

# Releasing HipShot

Releases are an ad-hoc signed DMG on GitHub Releases. They are not notarized (that needs a paid Apple Developer account), so the README's Install section tells people how to get past the first-launch warning. Apple Silicon only: `build.sh` produces the architecture of the Mac it runs on.

## Checklist

1. **Bump the version.** In `Resources/Info.plist` raise `CFBundleShortVersionString` (what people see, e.g. `0.2.1`) and `CFBundleVersion` (the build number, which only ever goes up). Update the "Version x.y.z" line in the README's Status section to match.
2. **Smoke-test.** Run a few harnesses one at a time (see [CONTRIBUTING.md](../CONTRIBUTING.md)): at least `--smoke-typing`, `--smoke-minsize` and `--smoke-update` after `./build.sh debug`.
3. **Build the release.** Run `./release-adhoc.sh`. It builds with a neutral scratch path (so no home directory is embedded in the binary), checks the signature, packages the DMG and prints the SHA-256. Output: `dist/HipShot-<version>.dmg` and `dist/HipShot-<version>.dmg.sha256`.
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

If you ever get a paid Developer ID, `./release.sh` does the notarized version of all this. Override the identity and notarytool profile defaults at the top of the script (they are the original author's) with `HIPSHOT_SIGN_IDENTITY` and `HIPSHOT_NOTARY_PROFILE`. A notarized DMG opens without the first-launch warning, and the README's Install section could then drop the Open Anyway steps.

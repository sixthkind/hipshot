# Developing HipShot

HipShot is built for personal use and shared as-is, so there is no roadmap and no guarantee a pull request gets merged — but bug reports are welcome, and if you want to build on it yourself, this is what you need to know.

## Layout

Plain SwiftPM, no Xcode project. `Package.swift` builds a single executable target; `scripts/build.sh` wraps the binary in an app bundle (`LSUIElement`, signed with the `HipShot Self-Signed` certificate when the keychain has it, otherwise ad-hoc) and `scripts/release-adhoc.sh` makes the release DMG, and `scripts/release.sh` is the Developer-ID + notarization path for anyone with a paid account.

```
Sources/HipShot/           AppKit shell, SwiftUI views, Theme
Sources/HipShot/Chat/      providers, streaming clients, stores, web tools
Sources/HipShot/Terminal/  terminal mode: sessions, tab bar (SwiftTerm)
Resources/               Info.plist, app icon (AppIcon.icns, from icon.png), menu bar glyph source (hipshot.symbol.svg)
Tools/                   fake app-server fixtures used by the smoke harnesses
scripts/                 build, install/uninstall, backup/restore, version bump, release
```

To change the app icon, replace `Resources/icon.png` (1024×1024) and run `Resources/make-icns.sh`; it rebuilds `AppIcon.icns` with `sips` and `iconutil`.

The menu bar glyph is drawn in code from the outline in `Resources/hipshot.symbol.svg` (`MenuBarIcon.swift`), not loaded from a catalog: SwiftPM's native build copies an `.xcassets` without compiling it. If the glyph changes, regenerate the point list there.

In-panel shortcuts (`AppShortcut` in `Shortcuts.swift`) are stored in our own defaults keys and recorded with `ShortcutRecorder`. Don't declare them as `KeyboardShortcuts.Name`s: that library registers every named shortcut as a system-wide hotkey, which swallows ⌘N, ⌘T and friends from every app. Only the global toggle uses it.

`KeyboardShortcuts` is pinned to exactly 1.15.0: later versions use `#Preview` macros, which need full Xcode and fail to compile with the Command Line Tools alone.

## Test harnesses

`./scripts/build.sh debug` produces `.build/debug/HipShot`, which doubles as a headless test harness — there is no XCTest suite; the flags below are the test suite. (Go through the script rather than a bare `swift build`: it pins the build backend and, on Command Line Tools whose default SDK needs Xcode's SwiftUI macro plugin, the SDK.)

```sh
HIPSHOT_API_KEY=… .build/debug/HipShot --smoke              # live streaming round-trip
HIPSHOT_API_KEY=… .build/debug/HipShot --smoke-search       # tool-calling loop
.build/debug/HipShot --smoke-file <path>                    # attachment extraction
.build/debug/HipShot --smoke-typing                         # composer latency budget
.build/debug/HipShot --smoke-scroll                         # transcript scroll perf
.build/debug/HipShot --smoke-find                           # find-in-chat behavior
```

`--smoke-persist`, `--smoke-history`, `--smoke-minsize`, `--smoke-pasteable`, `--smoke-providers`, `--smoke-accent` and `--smoke-typewriter` cover the rest. `--check-codex-app-server` checks the installed Codex, its sign-in and available model catalog without starting a model turn; `--smoke-codex-refresh-coalescing` verifies overlapping checks share one process. `--shot <settings|general|switcher|transcript|thinking|accent> <path> [--dark|--light]` renders a view to PNG in-process (`transcript` forces a solid panel — glass has no backdrop to composite against offscreen — and seeds itself through `ConversationStore.save` so the shot exercises the real restore path).

The check-list harnesses share `CheckLog` (`check` / `finish`) and the GUI ones share `composerTextView(in:)`, `sendKey(...)` and `sendArrow(...)` — add to those rather than re-declaring a local copy.

Five more need neither network nor GUI, plus one that drives the real composer:

```sh
.build/debug/HipShot --smoke-rerun         # Retry / Edit prompt truncation, fork safety, ↑ history storage
.build/debug/HipShot --smoke-chat-search   # cross-conversation body search + excerpts
.build/debug/HipShot --smoke-reasoning     # reasoning wire spellings, waiting-row line, metrics-neutral styling
.build/debug/HipShot --smoke-update        # version ordering + GitHub release decoding
.build/debug/HipShot --smoke-backdrop      # when the background blur shows
.build/debug/HipShot --smoke-recall        # ↑/↓ prompt recall through real arrow-key events (GUI)
```

Three harnesses drive a fake app-server instead of the real one, so they cost no subscription quota and need no Codex install:

```sh
.build/debug/HipShot --smoke-codex-app-server-streaming    Tools/fake-codex-stream
.build/debug/HipShot --smoke-codex-app-server-timeout      Tools/fake-codex-stall
.build/debug/HipShot --smoke-codex-app-server-backpressure Tools/fake-codex-wedge
```

They guard, in order: turn assembly and notification ordering (both agent messages must survive, the first delta must not wait on the `turn/start` response, a replayed `item/completed` must not duplicate its item, and a `willRetry` error must drop the aborted in-flight partial and surface a retry status rather than gluing the re-stream onto it in silence — plus the same three rules for reasoning: summary parts of one item stay separate thoughts, raw reasoning loses to a summary, and a retry drops the aborted thinking); recovery from a process that goes silent mid-turn; and the rule that a process which stops draining its stdin cannot wedge HipShot — never hold a lock across the blocking write, or Stop and the watchdog both block behind it.

Two rules when running these:

- Each GUI harness builds a real key window, so **run them one at a time**, not back-to-back — otherwise they fight over key status and stray keystrokes land in the wrong field, failing spuriously.
- The performance harnesses fail on main-thread stalls, so run `--smoke-typing` and `--smoke-scroll` after touching the transcript, the composer or panel sizing.
- `--smoke-history` and `--smoke-recall` locate real controls by their placeholder text, so renaming one is a harness change too — that is the point, not an annoyance.

## Performance constraints

Responsiveness is a hard requirement, and several obvious-looking changes break it badly. Before touching the transcript or composer, know that: the transcript is a plain `VStack` (a `LazyVStack` fights `NSScrollView` into a freeze), message rows are `Equatable`-gated so a streaming tick re-renders only the changed row, the root `NSHostingView` has `sizingOptions = []` so composer resizing can't re-measure the whole tree, and panel show/hide animates a `CALayer` transform rather than the window frame. Visual fidelity matters; implementation fidelity does not — prefer the cheapest technique that looks the same.

## Releasing

To run a dev build beside your installed app, use `./scripts/build.sh debug --dev && open "dist/HipShot Dev.app"`: it has its own bundle id (`com.sixthkind.hipshot.dev`) and data folder (`~/Library/Application Support/HipShot Dev`), so nothing is shared; set a different global hotkey in it if both run at once. To try a build in place, run `./scripts/build.sh && ./scripts/install.sh` (not a Finder drag; RELEASES.md explains why). To test a fresh install, `./scripts/backup-and-uninstall.sh` and later `./scripts/restore.sh` (`./scripts/uninstall.sh` wipes without a backup). Releases are self-signed, not notarized: `./scripts/bump-version.sh <version>` sets the version (plist and README, comments intact), then `./scripts/release-adhoc.sh` builds, packages `dist/HipShot-<version>.dmg` and writes its `.sha256`. The steps, including the one-time signing certificate (without it, folder permissions reset on every build) and the tag naming the in-app update checker depends on, are in [RELEASES.md](RELEASES.md).

`./scripts/release.sh` is the notarized path. It signs with a Developer ID, notarizes and staples the app and the disk image, then verifies them as Gatekeeper would. It needs a paid Apple Developer account and a stored notarytool profile; the identity and profile defaults at the top of the script belong to the original author, so override them with `HIPSHOT_SIGN_IDENTITY` and `HIPSHOT_NOTARY_PROFILE`.

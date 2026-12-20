# HipShot

[![License: MIT](https://img.shields.io/github/license/sixthkind/hipshot)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-blue)
![Latest release](https://img.shields.io/github/v/release/sixthkind/hipshot)

<img src="Resources/icon.png" alt="Resources icon" width="150"/>

HipShot is a small macOS panel for quick AI chats and a terminal, one hotkey away. It's meant for short, often throwaway conversations that don't need a frontier model, so it works well with lighter, locally run ones.

Press a global hotkey (default **⌥Space**) and the panel appears with the input already focused. Pin it to keep a conversation on screen as a reference while you work.

<p align="center"><img src="Resources/screenshot.png" width="720" alt="HipShot panel over a desktop"></p>


## Features

- **Instant panel** — a non-activating `NSPanel`, so showing it never steals focus from the app underneath and dismissing it returns focus immediately. Remembers where you last dragged it, and can be pinned open.
- **Any OpenAI-compatible provider** — OpenAI, OpenRouter, or any custom endpoint, plus local models via Ollama or LM Studio (no API key needed). Switch provider and model from a pill in the panel header.
- **Slash commands** — your own prompt templates with a `{input}` placeholder and an autocomplete popup when the draft starts with `/`.
- **Retry the last answer** — with a different model if you like: switch the pill, press Retry. *Edit prompt* puts your last message back in the composer instead, and **↑** in an empty composer walks back through prompts you've sent.
- **See the thinking** — while a reasoning model works, its thoughts scroll in a small window you can expand; once the answer lands they fold into a collapsed *Reasoning* section above it.
- **Search your chats** — ⌘Y searches what was actually said, not just chat titles, and shows the matching line.
- **Large editor** — the input capsule morphs into a full draft editor for longer prompts.
- **Your own shortcuts** — the global hotkey and every in-panel shortcut can be re-recorded in Settings › Shortcuts.
- **New chat after a break** (Settings › General › New Chat) — reopening HipShot after it has been closed for a while starts a fresh chat; the old one stays in History. Choose Every time, 1, 5 (default), 10 or 30 minutes, 1, 2 or 6 hours, or Never. Terminal mode is not affected.
- **Liquid-glass look** on macOS 26 (translucent panel with an adjustable tint), a solid fallback below that, Light/Dark/Auto appearance, four accent presets plus a custom color picker, and full support for Reduce Motion / Reduce Transparency.
- **Notch panel style** (Settings › General › Panel) — the panel drops down from the top of the screen, out of the notch on MacBooks, as a black island with the header pills either side of the notch. It grows with the conversation, has a resize grip, stays put when you switch desktops, and shows a small status extension next to the notch while a reply streams or finishes in the background.
- **Terminal mode** (on by default; turn it off in Settings › Terminal) — a real terminal in the panel, in both styles, for Claude Code, Codex, opencode or anything else you run in a shell. Terminals open as tabs in the folder the current tab is in; the tab shows the running program's title, or the folder name before one starts. An optional quick-start mode instead asks for a folder and offers buttons that type a command such as `claude` into the new shell. Sessions keep running while the panel is hidden, and end when you close them or quit HipShot. It runs with your own privileges, exactly like Terminal.app; HipShot stores nothing it prints. Built on [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm).

## Install

Download the latest `HipShot-x.y.z.dmg` from [Releases](https://github.com/sixthkind/hipshot/releases), open it, and drag HipShot to Applications.

The app is self-signed and **not notarized** (there is no paid Apple Developer account behind it), so macOS blocks the first launch with a "cannot be opened" or "could not verify" warning. This is a one-time step, and you only need one of these:

- Open **System Settings › Privacy & Security**, scroll to the message about HipShot, and click **Open Anyway**. (Right-click › Open no longer bypasses the warning on current macOS.)
- Or run `xattr -dr com.apple.quarantine /Applications/HipShot.app` in Terminal, then open the app as normal.

When a program in HipShot's terminal first touches a protected folder (Desktop, Documents, Downloads), macOS asks once whether HipShot may access it. The answer is kept across updates.

Each release publishes a `.sha256` file next to the DMG. To check your download, run `shasum -a 256 -c HipShot-x.y.z.dmg.sha256` in the folder it's in. If you would rather not bypass the warning at all, [build from source](#build-from-source): a build you make yourself opens without it.

Requires **macOS 14 or later** on **Apple Silicon** (the releases are arm64-only; Intel Macs can build from source). The liquid-glass backdrop needs macOS 26; older systems get a solid panel.

### Uninstall

Quit HipShot, turn off **Launch at login** in Settings if you use it, then delete `/Applications/HipShot.app`. Your chats and API keys are in `~/Library/Application Support/HipShot` and your settings in `~/Library/Preferences/com.sixthkind.hipshot.plist`; delete those too to remove every trace. From a clone of this repo, `./scripts/uninstall.sh` does all of it (`./scripts/backup-and-uninstall.sh` keeps a copy you can bring back with `./scripts/restore.sh`).

## Build from source

Needs a Swift toolchain — Xcode, or just the Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/sixthkind/hipshot.git
cd hipshot
./scripts/build.sh              # release build → dist/HipShot.app
open dist/HipShot.app
```

`./scripts/build.sh debug` builds the debug configuration. The script wraps the SwiftPM binary in an app bundle and signs it with a certificate named `HipShot Self-Signed` if your keychain has one, otherwise ad-hoc (fine for a quick try, but macOS then asks for folder access again after every rebuild). `HIPSHOT_SIGN_IDENTITY` picks any other certificate. `./scripts/release-adhoc.sh` is the release path: it makes the `dist/HipShot-x.y.z.dmg` and its `.sha256` that go on GitHub Releases (see [RELEASES.md](RELEASES.md), which also covers creating the certificate). `./scripts/release.sh` is the alternative for someone with a paid Developer ID: it signs, notarizes and staples both the app and the disk image, using their certificate and notarytool profile.

There is no Xcode project — it's plain SwiftPM (`Package.swift`) plus `scripts/build.sh`.

## Setup

Open Settings from the menu bar icon or **⌘,** inside the panel. It has five tabs:

- **General** — appearance, accent color, panel style (floating or notch), whether chat and terminal remember their expanded size separately, glass tint, and update checks.
- **Providers** — pick a preset or add a custom OpenAI-compatible endpoint, paste an API key, and fetch the model list. **Add Provider…** also offers a *Free tiers* section (Groq, Google Gemini, Mistral, Cerebras, NVIDIA NIM, Cohere, Hugging Face) that fills in the right base URL and links to where you get a key. **Web Search** sits below the provider list: turn web access on or off and choose the engine. Tavily and Brave need a key; DuckDuckGo doesn't. ChatGPT-subscription access has two separate presets:
    - *OpenAI (Codex app-server)*: preferred. You must install and update Codex yourself, run `codex login` in Terminal, and make sure HipShot can find the `codex` executable (an explicit path field is available). HipShot only starts the local app-server; it does not install Codex or own or copy its login.
    - *OpenAI subscription (unofficial)*: the direct OAuth flow. It opens your browser and needs port 1455 during sign-in. Because it calls a backend not documented for third-party apps, it may break and may carry account or terms risk.
- **Commands** — edit the system prompt and define slash commands.
- **Shortcuts** — record the global hotkey and every in-panel shortcut (see [Keyboard shortcuts](#keyboard-shortcuts)).
- **Terminal** — turn terminal mode on, choose the shell, and set the quick-start programs.

HipShot checks GitHub Releases once a day and tells you in Settings › General (and in the menu bar icon's menu) when a newer version exists. It never downloads or installs anything — you update by opening the release page and dragging the new build to Applications, the same way you installed it. Turn the check off in Settings › General.

Local models need no key at all: run Ollama and pick its preset, or point a custom endpoint at LM Studio's server.

### Where things are stored

| What | Where |
| --- | --- |
| Providers, models, preferences | `UserDefaults` (`com.sixthkind.hipshot`) |
| API keys & OAuth tokens | `~/Library/Application Support/HipShot/secrets.json` (chmod 600) |
| Conversations | `~/Library/Application Support/HipShot/conversations/*.json` |

Secrets are a plain JSON file, not the Keychain: builds from source are ad-hoc signed, so every rebuild changes the binary identity, and macOS would then demand the login-keychain password on every launch. The file matches the trust model of the `.env` the keys usually come from.

## Keyboard shortcuts

Defaults are below; all of them except Esc, ⌘W, ⌘, and the text-entry keys can be changed in Settings › Shortcuts. The in-panel ones only apply while the panel is focused — only the global hotkey works system-wide.

| | |
| --- | --- |
| ⌥Space | show / hide the panel (global) |
| Esc | hide the panel |
| ⌘N | new chat (new terminal tab in terminal mode) |
| ⌘Y | history popover (↑/↓ select, ↩ open, ⌘⌫ delete) |
| ⌘F | expand the panel to a large part of the screen, and back (a bigger window, not macOS full screen; the choice is remembered until you turn it off) |
| ⇧⌘F | find in chat (⌘G / ⇧⌘G or ↑/↓ to step, Esc to close) |
| ⌘E | large draft editor |
| ⌘↩ | send |
| ⌘P | pin the panel open |
| ⇧⌘T | switch between chat and terminal (when enabled) |
| ⌘T / ⌘W | new / close terminal tab (in terminal mode) |
| ⌘[ / ⌘] (or ⌥⌘← / ⌥⌘→) | previous / next terminal tab, or in chat back / forward through your conversation history |
| ⌘, | Settings |
| ↩ | newline |
| ↑ / ↓ | recall prompts you've sent (empty composer only) |

## Development

`./scripts/build.sh debug` produces `.build/debug/HipShot`, which doubles as a headless test harness — there is no XCTest suite, the `--smoke-*` flags are the test suite:

```sh
HIPSHOT_API_KEY=… .build/debug/HipShot --smoke              # live streaming round-trip
.build/debug/HipShot --smoke-typing                         # composer latency budget
.build/debug/HipShot --smoke-find                           # find-in-chat behavior
```

A dozen more cover attachments, persistence, providers, prompt recall, cross-chat search, reasoning, the typewriter reveal and the Codex app-server transport (against fake fixtures, so they cost no subscription quota). See [CONTRIBUTING.md](CONTRIBUTING.md) for the full list, the rules for running them, and the performance constraints to respect when changing the transcript or composer.

## License

MIT — see [LICENSE](LICENSE).

## Status

Version 0.2.2 — built for personal use and shared as-is. Out of scope by design: model-controlled code execution, arbitrary tool plugins, voice, multi-window.

The direct ChatGPT-subscription path is unofficial and potentially risky; it is retained for existing users but may break or conflict with account/usage terms. The preferred alternative delegates to the user's own Codex installation through the experimental `codex app-server` protocol. That path requires the user to install, authenticate, and maintain Codex, and may need compatibility updates as the protocol evolves.

---

<sub>HipShot began as a fork of [PopChat](https://github.com/lec77/PopChat) by [Le Chen](https://github.com/lec77), used under the [MIT License](LICENSE). Terminal mode is built on [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) by Miguel de Icaza (MIT).</sub>

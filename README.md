# HipShot

[![License: MIT](https://img.shields.io/github/license/sixthkind/hipshot)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-blue)
![Latest release](https://img.shields.io/github/v/release/sixthkind/hipshot)

<p align="center"><img src="Resources/icon.png" alt="Resources icon" width="150"/></p>

HipShot is a small macOS panel for quick AI chats and a terminal, always there for those *quickfire* answers you don't want to commit a whole claude session to.

## Chat

Press a global hotkey (default **⌥Space**) to talk to your robot buddy from anywhere.

<p align="center"><img src="Resources/screenshot1.png" width="720" alt="HipShot panel over a desktop"></p>

It *shoots* out of your notch to answer anything you need. No more switching to a dedicated window to get a quick answer.

It works well with locally run models in ollama, or lightweight/free cloud models (like openrouter/free)

## Terminal
Once you try it, you'll be pretty annoyed that the big labs keep their expensive frontier model subscriptions locked to their own apps -- Which Is why I added a terminal, letting you launch your favorite coding harness. Run claude code, codex, opencode, or any other command line interface straight from your macbook's beautiful notch.

<p align="center"><img src="Resources/screenshot2.png" width="720" alt="HipShot panel over a desktop"></p>

There's status indicator in your notch, so you can monitor your little bots, and know when they need some attention.


## Panel
You can also choose to have a floating panel instead of working in your macbook's giant forehead. I don't know why you'd want to, but it's there if you do.

<p align="center"><img src="Resources/screenshot3.png" width="720" alt="HipShot panel over a desktop"></p>


## Features

- **Instant panel** 
- **Any OpenAI-compatible provider** 
- **Slash commands** 
- **Retry the last answer** 
- **See the thinking** 
- **Search your chats** 
- **Large editor** 
- **Your own shortcuts** 
- **New chat after a break** 
- **Liquid-glass** 
- **Notch panel style** 
- **Terminal mode**

## Install

Download the latest `HipShot-x.y.z.dmg` from [Releases](https://github.com/sixthkind/hipshot/releases), open it, and drag HipShot to Applications.

The app is self-signed and **not notarized** (there is no paid Apple Developer account behind it), so macOS blocks the first launch with a "cannot be opened" or "could not verify" warning. This is a one-time step, and you only need one of these:

- Open **System Settings › Privacy & Security**, scroll to the message about HipShot, and click **Open Anyway**.
- Or run `xattr -dr com.apple.quarantine /Applications/HipShot.app` in Terminal, then open the app as normal.

When a program in HipShot's terminal first touches a protected folder (Desktop, Documents, Downloads), macOS asks once whether HipShot may access it.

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
- **Providers** — pick a preset or add a custom OpenAI-compatible endpoint, paste an API key, and fetch the model list.
- **Commands** — edit the system prompt and define slash commands.
- **Shortcuts** — record the global hotkey and every in-panel shortcut (see [Keyboard shortcuts](#keyboard-shortcuts)).
- **Terminal** — turn terminal mode on, choose the shell, and set the quick-start programs.

HipShot checks GitHub Releases once a day and tells you in Settings › General (and in the menu bar icon's menu) when a newer version exists.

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

Version 0.2.3 — built for personal use and shared as-is. Out of scope by design: model-controlled code execution, arbitrary tool plugins, voice, multi-window.

The direct ChatGPT-subscription path is unofficial and potentially risky, so it is disabled in the app (`ProviderStore.directChatGPTEnabled`); its code is kept dormant. Instead, HipShot delegates to the user's own Codex installation through the experimental `codex app-server` protocol. That path requires the user to install, authenticate, and maintain Codex, and may need compatibility updates as the protocol evolves.

Similarly, **Add Provider → Subscriptions → OpenCode (installed app)** drives your own `opencode acp` process to use OpenCode Go and OpenCode's free models. HipShot switches OpenCode to a built-in agent with every tool denied (and blocks the message if that switch isn't confirmed), sends text only for now, and never touches your OpenCode config or credentials. Check it with `.build/debug/HipShot --smoke-opencode` (uses a little Go quota).

**Add Provider → Subscriptions → Claude Code (installed app)** runs your own signed-in `claude` in its non-interactive mode (`claude -p`), one process per message, using your Claude plan. Every tool is switched off (web search only when the globe is on), your hooks, plugins and MCP servers are ignored, and the message is stopped if Claude Code reports any other tool. Nothing is saved to your Claude Code history. Models are the `sonnet`, `opus`, `fable` and `haiku` aliases, which always point at the newest model of each. Text only for now. Check it with `.build/debug/HipShot --check-claudecode` (no usage) or `--smoke-claudecode` (a few short haiku turns). This is meant for your own use of your own subscription; Anthropic doesn't allow third-party apps to offer claude.ai sign-in to their users.

---

<sub>HipShot began as a fork of [PopChat](https://github.com/lec77/PopChat) by [Le Chen](https://github.com/lec77), used under the [MIT License](LICENSE). Terminal mode is built on [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) by Miguel de Icaza (MIT).</sub>

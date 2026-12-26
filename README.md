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
Sometimes you want your coding harness rather than a chat, so there's a terminal too. Run Claude Code, Codex, OpenCode, or any other command line tool straight from your MacBook's beautiful notch. (If you'd rather just *chat* with the plan you already pay for, see [Using your own subscriptions](#using-your-own-subscriptions).)

<p align="center"><img src="Resources/screenshot2.png" width="720" alt="HipShot panel over a desktop"></p>

Tabs are grouped into **projects**: the selector at the top left (where the model picker sits in chat) switches between groups of tabs or starts a new one (**⌘N**), and **⌘B** cycles through them. Each project is named after its first tab's folder until you rename it with the pencil in the selector (clear the name to go back to the folder).

There's status indicator in your notch, so you can monitor your little bots, and know when they need some attention.

## Monitor

Monitor with the agents window. It shows all your agents, their current status, as well as API costs and usage for subscriptions.

<p align="center"><img src="Resources/screenshot4.png" width="720" alt="HipShot agent monitor"></p>

It taps harness CLI info directly, so it is always accurate. It also displays live monitoring from harnesses when used in other apps. You can see activity directly in the notch.

<p align="center"><img src="Resources/screenshot5.png" width="720" alt="HipShot agent notch"></p>

## Panel
You can also choose to have a floating panel instead of working in your macbook's giant forehead. I don't know why you'd want to do that, but it's there if you do.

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

- **General** — appearance, accent color, panel style (floating or notch), whether chat and terminal remember their expanded size separately, an optional blur behind the panel, glass tint, and update checks.
- **Providers** — pick a preset or add a custom OpenAI-compatible endpoint, paste an API key, and fetch the model list. Any provider can be removed (Remove Provider… at the bottom of its settings); OpenRouter, Ollama and the others come back from **Add Provider…**.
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

Defaults are below, grouped as in Settings › Shortcuts, where all of them except Esc, ⌘, and the text-entry keys can be changed. Apart from the system-wide hotkey, they only apply while the panel is focused.

**System-wide**

| | |
| --- | --- |
| ⌥Space | show / hide the panel, from any app |

**Global** (chat and terminal mode)

| | |
| --- | --- |
| ⌘N | new chat (new project in terminal mode) |
| ⌘M | model selector, or the project selector in terminal mode (↑/↓ move, ←/→ switch between provider, model and effort columns, ↩ pick) |
| ⌘P | pin the panel on top |
| ⌘F | expand the panel to a large part of the screen, and back (a bigger window, not macOS full screen; the choice is remembered until you turn it off) |
| ⌘+ / ⌘− | bigger / smaller text (chat and terminal sizes are kept separately; the chat's is also in Settings › General) |
| ⇧⌘B | turn the background blur on / off |
| Esc | hide the panel |
| ⌘, | Settings |

**Navigation**

| | |
| --- | --- |
| ⇧⌘T | switch between chat and terminal (when terminal mode is on) |
| ⌘[ / ⌘] (or ⌥⌘← / ⌥⌘→) | in chat, one conversation older / newer (the chat's title shows briefly; ⌘] from the newest opens a new chat); in terminal mode, previous / next tab |

**Chat**

| | |
| --- | --- |
| ⌘Y | history popover (↑/↓ select, ↩ open, ⌘⌫ delete) |
| ⌘↩ | send |
| ↩ | newline |
| ↑ / ↓ | recall prompts you've sent (empty composer only) |
| ⌘D | large draft editor |
| ⌘C | copy the latest response (when nothing is selected; with a selection it's the usual Copy) |
| ⌘E | edit your last prompt (puts it back in the composer; earlier prompts stay locked, and ⌘E and ⌘R come back once you send) |
| ⌘R | retry the latest response |
| ⇧⌘F | find in chat (⌘G / ⇧⌘G or ↑/↓ to step, Esc to close) |

**Terminal**

| | |
| --- | --- |
| ⌘T / ⌘W | new / close tab |
| ⌘B | change projects (cycles through them) |

## Development

`./scripts/build.sh debug` produces `.build/debug/HipShot`, which doubles as a headless test harness — there is no XCTest suite, the `--smoke-*` flags are the test suite:

```sh
HIPSHOT_API_KEY=… .build/debug/HipShot --smoke              # live streaming round-trip
.build/debug/HipShot --smoke-typing                         # composer latency budget
.build/debug/HipShot --smoke-find                           # find-in-chat behavior
```

A dozen more cover attachments, persistence, providers, prompt recall, cross-chat search, reasoning, the typewriter reveal and the Codex app-server transport (against fake fixtures, so they cost no subscription quota). See [CONTRIBUTING.md](CONTRIBUTING.md) for the full list, the rules for running them, and the performance constraints to respect when changing the transcript or composer.

## Using your own subscriptions

HipShot can also chat through a coding CLI you have **already installed and signed into yourself**, so the replies come out of your own plan. Add one from **Settings › Providers › Add Provider › Subscriptions**:

| Provider | What HipShot runs | Billed to |
| --- | --- | --- |
| Codex (installed CLI) | your `codex app-server` | your ChatGPT plan |
| OpenCode (installed CLI) | your `opencode acp` | OpenCode Go / free models (paid models off by default) |
| Claude Code (installed CLI) | your `claude -p` | your Claude plan |

How it stays on the right side of each vendor's rules:

- **HipShot never signs you in, and never sees, stores or forwards your credentials.** Sign-in happens only in the vendor's own CLI (run `codex`, `opencode` or `claude` once in Terminal). HipShot doesn't install, update or modify those programs, or touch their config.
- **It's a chat transport, not an agent.** Each CLI runs in an empty scratch folder with every tool switched off (web search only when the globe is on), so it can't read your files or run commands. Your hooks, plugins and MCP servers are ignored. If a CLI reports any tool HipShot didn't ask for, the message is stopped before its reply is used.
- **Nothing piles up.** Each message is a fresh, throwaway session, and nothing is saved to your Codex, OpenCode or Claude Code history.
- **Text only for now** on OpenCode and Claude Code. Codex also takes images.
- **Claude Code models:** with **Prefer Latest Models** on (the default), you pick from `sonnet`, `opus`, `fable` and `haiku`, each always the newest version. Turn it off in the provider's settings to pick from every version your Claude Code offers, such as `claude-opus-4-8`. The list comes from Claude Code itself, without using any of your plan.

This is meant for **personal use of your own subscription on your own Mac**: no shared accounts, no hosting it for others. Your use stays subject to each vendor's terms and usage limits, which can change at any time. The Codex app-server protocol is experimental and may need compatibility updates.

HipShot is an independent project. It is not affiliated with, endorsed by or sponsored by Anthropic, OpenAI or OpenCode. Claude and Claude Code are trademarks of Anthropic; Codex and ChatGPT are trademarks of OpenAI. The names are used here only to say which installed program HipShot launches.

Checks: `.build/debug/HipShot --check-claudecode` (no usage), `--smoke-claudecode` (a few short haiku turns), `--smoke-opencode` (a little Go quota), `--check-codex-app-server` (no usage).

## License

MIT — see [LICENSE](LICENSE).

## Status

Version 0.2.8 — built for personal use and shared as-is. Out of scope by design: model-controlled code execution, arbitrary tool plugins, voice, multi-window.

---

<sub>HipShot began as a fork of [PopChat](https://github.com/lec77/PopChat) by [Le Chen](https://github.com/lec77), used under the [MIT License](LICENSE). Terminal mode is built on [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) by Miguel de Icaza (MIT).</sub>

import AppKit
import SwiftUI
import KeyboardShortcuts
import ServiceManagement

/// System Settings-style window: toolbar tabs over a grouped form per tab.
struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, providers, commands, shortcuts, terminal, agents

        var id: String { rawValue }
        var label: String {
            switch self {
            case .general: "General"
            case .providers: "Providers"
            case .commands: "Commands"
            case .shortcuts: "Shortcuts"
            case .terminal: "Terminal"
            case .agents: "Monitor"
            }
        }
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .providers: "key"
            case .commands: "slash.circle"
            case .shortcuts: "keyboard"
            case .terminal: "terminal"
            case .agents: "gauge.with.dots.needle.33percent"
            }
        }
    }

    @ObservedObject var store: ProviderStore
    @ObservedObject var shortcutStore: ShortcutStore
    @ObservedObject var updates: UpdateChecker
    @State private var tab: Tab
    @State private var searchKeyDraft = ""
    @State private var systemPromptDraft = ChatStore.systemPrompt
    @AppStorage("searchEngine") private var searchEngine = SearchEngineChoice.duckduckgo.rawValue
    @AppStorage("webSearchEnabled") private var webEnabled = true
    @AppStorage(AppDefaults.terminalEnabledKey) private var terminalEnabled = AppDefaults.terminalEnabledDefault
    @AppStorage(AppDefaults.closeOnDesktopChangeKey) private var closeOnDesktopChange = AppDefaults.closeOnDesktopChangeDefault
    @AppStorage(AppDefaults.blurBackgroundKey) private var blurBackground = AppDefaults.blurBackgroundDefault
    @AppStorage("terminalQuickStartMode") private var terminalQuickStartMode = false
    @AppStorage("terminalNewTabInCurrentFolder") private var terminalNewTabInCurrentFolder = true
    @AppStorage("terminalShell") private var terminalShell = ""
    @AppStorage("terminalQuickStarts") private var terminalQuickStarts = "claude, codex, opencode"
    @AppStorage("terminalFontSize") private var terminalFontSize = 12.0
    @AppStorage(TextSize.chatKey) private var chatFontSize = TextSize.chatDefault
    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    @AppStorage("customAccentColor") private var customAccentHex = ""
    @AppStorage("bubbleStyle") private var bubbleStyleRaw = BubbleStyle.accentTint.rawValue
    @AppStorage("streamingMode") private var streamingModeRaw = StreamingMode.perCharacter.rawValue
    @AppStorage(PanelController.separateSizesKey) private var separateSizes = false
    @AppStorage(NewChatTimeout.key) private var newChatAfter = NewChatTimeout.defaultValue
    @AppStorage("liquidGlass") private var liquidGlass = true
    @AppStorage(PanelStyle.key) private var panelStyleRaw = PanelStyle.defaultStyle.rawValue
    @AppStorage("panelTint") private var panelTint = -1.0
    @AppStorage("appearance") private var appearanceRaw = AppearanceChoice.auto.rawValue
    @AppStorage(UpdateChecker.automaticChecksKey) private var automaticUpdateChecks = true
    @AppStorage(CodexAppServerClient.executablePathKey) private var codexExecutablePath = ""
    @AppStorage(OpenCodeACPClient.executablePathKey) private var openCodeExecutablePath = ""
    @AppStorage(ClaudeCodeClient.executablePathKey) private var claudeCodeExecutablePath = ""
    @AppStorage(ClaudeCodeClient.preferLatestModelsKey) private var claudeCodePrefersLatestModels = true
    @AppStorage(OpenCodeACPClient.ModelGroup.go.defaultsKey) private var openCodeGoModels = true
    @AppStorage(OpenCodeACPClient.ModelGroup.free.defaultsKey) private var openCodeFreeModels = true
    @AppStorage(OpenCodeACPClient.ModelGroup.paid.defaultsKey) private var openCodePaidModels = false
    @FocusState private var focusedCommandName: UUID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemError: String?

    /// Custom provider awaiting delete confirmation (removal drops its API key).
    @State private var providerPendingDeletion: UUID?
    /// The one provider row disclosed for editing (delta 5, 7b). Nothing here
    /// touches `store.selectedID` — Settings is a catalog, the panel's pill owns
    /// what is live.
    @State private var editingID: UUID?
    /// Non-nil only from the design-QA harness, which needs a row already
    /// disclosed to render the editor band.
    private let initialEditingID: UUID?
    /// API-key draft, scoped to `editingID`. Reloaded on every expand; the old
    /// `apiKeyDraft` + `onChange(of: store.selectedID)` pair is exactly the
    /// coupling delta 5 removes.
    @State private var keyDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: ProviderStore, shortcutStore: ShortcutStore,
        updates: UpdateChecker, tab: Tab = .general, editing: UUID? = nil
    ) {
        self.store = store
        self.shortcutStore = shortcutStore
        self.updates = updates
        _tab = State(initialValue: tab)
        initialEditingID = editing
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch tab {
                case .general: generalTab
                case .providers: providersTab
                case .commands: commandsTab
                case .shortcuts: shortcutsTab
                case .terminal: terminalTab
                case .agents: AgentsSettingsTab()
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 540, height: 620)
        .onAppear { searchKeyDraft = currentSearchKey() }
        .onChange(of: searchEngine) { _, _ in searchKeyDraft = currentSearchKey() }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(Tab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 19))
                        Text(item.label)
                            .font(.system(size: 10.5))
                    }
                    .frame(width: 76, height: 52)
                    .background(
                        tab == item ? Color.primary.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .foregroundStyle(tab == item ? Color.accentColor : Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
            Section {
                Toggle("Launch HipShot at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                            loginItemError = nil
                        } catch {
                            loginItemError = "Couldn't update login item: \(error.localizedDescription)"
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let error = loginItemError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Section {
                updateRow
                Toggle("Check for updates automatically", isOn: $automaticUpdateChecks)
            } footer: {
                Text("HipShot checks GitHub Releases once a day and tells you when a newer version exists. It never downloads or installs anything — updating is opening the release page and dragging the new build to Applications, same as the first time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Panel style", selection: $panelStyleRaw) {
                    ForEach(PanelStyle.allCases) { style in
                        Text(style.label).tag(style.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("Separate sizes for chat and terminal", isOn: $separateSizes)
                Toggle("Close when switching desktops", isOn: $closeOnDesktopChange)
                blurBackgroundRow
            } header: {
                Text("Panel")
            } footer: {
                Text("Notch: HipShot drops down from the top of the screen, from the notch on MacBooks, as a black panel. Takes effect the next time the panel opens. Default: Notch. Separate sizes: chat and terminal each remember whether the panel is expanded (⌘F), and switching between them grows or shrinks the panel to match. Off, one choice covers both. Close when switching desktops: swiping to another desktop hides the panel (unless it's pinned). Off, it stays open across desktops. Blur background: blurs the rest of the display HipShot is on for as long as the panel is open, including while it's pinned.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Start a new chat after", selection: $newChatAfter) {
                    ForEach(NewChatTimeout.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                }
            } header: {
                Text("New Chat")
            } footer: {
                Text("When HipShot has been closed this long, opening it starts a new chat. Your previous chat stays in History. Every time starts a new chat whenever the panel opens; Never always resumes the last one. Default: 5 minutes. Terminal mode is not affected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                appearanceRow
                accentRow
                textSizeRow
                Picker("Your message style", selection: $bubbleStyleRaw) {
                    ForEach(BubbleStyle.allCases) { style in
                        Text(style.label).tag(style.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                liquidGlassRow
                panelTintRow
                Picker("Streaming text", selection: $streamingModeRaw) {
                    ForEach(StreamingMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                previewRow
            } header: {
                Text("Chat Style")
            } footer: {
                Text("Applies to your messages in the panel. Custom opens a picker for any accent color; Accent fill flips its text between black and white for whichever reads better. Streaming text: Per-character fades in glyph by glyph, Per-sentence commits a sentence at a time. Text size covers the chat and its message box; terminals have their own under Terminal. Defaults: Accent tint, Blue, Per-character streaming, second-smallest text. Panel tint defaults to the system glass appearance; the slider overrides it for HipShot only. Reduce Transparency always wins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var updateRow: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("HipShot \(UpdateChecker.currentVersion)")
                switch updates.state {
                case .idle:
                    EmptyView()
                case .checking:
                    Text("Checking…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                case .upToDate:
                    Text("Up to date")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                case .available(let release):
                    Text("Version \(release.version) is available")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.color(accentHex))
                case .failed(let message):
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let release = updates.availableRelease {
                Link("What's new…", destination: release.page)
                    .font(.system(size: 11))
            }
            Button("Check Now") { updates.check(userInitiated: true) }
                .disabled(updates.state == .checking)
        }
    }

    /// One notch per chat text size, the same ones ⌘+ / ⌘− step through.
    private var textSizeRow: some View {
        LabeledContent("Text size") {
            HStack(spacing: 8) {
                Text("A").font(.system(size: 11)).foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(TextSize.chatNotch(chatFontSize)) },
                        set: { chatFontSize = TextSize.chatSizes[Int($0.rounded())] }
                    ),
                    in: 0...Double(TextSize.chatSizes.count - 1),
                    step: 1
                )
                .labelsHidden()
                .frame(width: 180)
                .accessibilityLabel("Text size")
                .accessibilityValue("\(Int(TextSize.chatSizes[TextSize.chatNotch(chatFontSize)])) points")
                Text("A").font(.system(size: 17)).foregroundStyle(.secondary)
            }
        }
    }

    /// Auto / Light / Dark (4f). Applied through NSApp.appearance so every
    /// window flips together; Auto (nil) tracks the system live.
    private var appearanceRow: some View {
        Picker("Appearance", selection: $appearanceRaw) {
            ForEach(AppearanceChoice.allCases) { choice in
                Text(choice.label).tag(choice.rawValue)
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: appearanceRaw) { _, _ in
            AppearanceChoice.applyCurrent()
        }
    }

    /// Four presets, then the rainbow-ringed custom swatch (AccentPicker.swift)
    /// separated by a hairline so it reads as "or make your own" rather than as
    /// a fifth preset. The custom color lives in its own key, so selecting a
    /// preset and coming back doesn't lose it.
    private var accentRow: some View {
        HStack(spacing: 2) {
            Text("Accent color")
            Spacer()
            ForEach(Theme.accentOptions, id: \.self) { hex in
                accentSwatch(hex)
            }
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 16)
                .padding(.horizontal, 7)
            CustomAccentSwatch(accentHex: $accentHex, customHex: $customAccentHex)
            Text("Custom")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 3)
        }
    }

    private func accentSwatch(_ hex: String) -> some View {
        let selected = hex == accentHex
        return Button {
            accentHex = hex
        } label: {
            Circle()
                .fill(Theme.color(hex))
                .frame(width: 18, height: 18)
                .padding(2)
                .overlay(
                    Circle()
                        .strokeBorder(Theme.color(hex), lineWidth: 2)
                        .opacity(selected ? 1 : 0)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(hex)
    }

    private var blurBackgroundRow: some View {
        Toggle("Blur background when open", isOn: reduceTransparency ? .constant(false) : $blurBackground)
            .disabled(reduceTransparency)
    }

    private var liquidGlassRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Liquid glass", isOn: reduceTransparency ? .constant(false) : $liquidGlass)
                .disabled(reduceTransparency)
            Text(reduceTransparency
                ? "Off because Reduce Transparency is enabled in System Settings."
                : "Turn off for a solid panel and lower GPU use")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    // labelsHidden is load-bearing: a bare Slider reserves an EMPTY label slot
    // inside its frame, which squeezed the track and stranded "Clear" mid-row.
    private var panelTintRow: some View {
        let disabled = !liquidGlass || reduceTransparency
        return HStack(spacing: 8) {
            Text("Panel tint")
            Spacer()
            Text("Clear")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            Slider(
                value: Binding(
                    get: { panelTint < 0 ? 0.5 : panelTint },
                    set: { panelTint = $0 }
                ),
                in: 0...1
            )
            .labelsHidden()
            .frame(width: 180)
            Text("Tinted")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }

    private var previewRow: some View {
        let style = BubbleStyle(rawValue: bubbleStyleRaw) ?? .accentTint
        return HStack {
            Text("Preview")
                .foregroundStyle(.secondary)
            Spacer()
            Text("Looks good — ship it")
                .font(.system(size: 13))
                .foregroundStyle(Theme.bubbleForeground(style: style, accentHex: accentHex))
                .padding(.vertical, 9)
                .padding(.horizontal, 14)
                .background(
                    Theme.bubbleFill(style: style, accentHex: accentHex, dark: scheme == .dark),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
        }
    }

    // MARK: - Providers

    /// Pure catalog (delta 5, 7b): every provider, no radio, no selection. A row
    /// discloses in place; the live provider+model is chosen from the panel's pill.
    /// The old design made "click the row you want to paste a key into" silently
    /// switch what the next message used.
    /// Hand-built rather than a `Form`: the grouped Form owns the layout of every
    /// row it contains — it re-reads a label/field HStack as its own label/value
    /// row and sizes the control itself, so the 230pt fields and the full-bleed
    /// editor band are simply not expressible inside it (same family as the
    /// vertical-axis-TextField trap in Commands, delta 2 §4e). The card below
    /// reproduces the grouped chrome by hand.
    private var providersTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("Providers")
                    .font(.system(size: 11, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                VStack(spacing: 0) {
                    ForEach(Array(store.providers.enumerated()), id: \.element.id) { offset, provider in
                        if offset > 0 {
                            Divider().padding(.leading, 32).opacity(0.7)
                        }
                        providerRow(provider)
                        if editingID == provider.id {
                            editorBand(provider)
                        }
                    }
                    Divider().padding(.leading, 10).opacity(0.7)
                    addProviderRow
                }
                .background(
                    formCardBackground,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: editingID)
                Text("The live provider and model are picked from the pill in the chat panel — this list only manages what shows up there. Keys are stored locally, never synced.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 2)
                    .help("~/Library/Application Support/HipShot/secrets.json, user-only permissions.")
                webSearchSection
                    .padding(.top, 14)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 20)
        }
        .background(formPageBackground)
        .onExitCommand { collapseEditor() }
        .onAppear {
            if let id = initialEditingID { toggleEditor(id) }
        }
        .confirmationDialog(
            "Remove “\(store.providers.first { $0.id == providerPendingDeletion }?.name ?? "")”?",
            isPresented: Binding(get: { providerPendingDeletion != nil }, set: { if !$0 { providerPendingDeletion = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove Provider", role: .destructive) {
                if let id = providerPendingDeletion { store.remove(id) }
                providerPendingDeletion = nil
            }
            Button("Cancel", role: .cancel) { providerPendingDeletion = nil }
        } message: {
            Text("Its API key and fetched model list are deleted too.")
        }
    }

    /// Matches the grouped `Form` on the neighbouring tabs: same page color, and a
    /// group box that is a relative overlay on it rather than an absolute gray —
    /// so the card tracks the page in both appearances instead of needing two
    /// hand-picked constants that drift with the system.
    private var formPageBackground: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    private var formCardBackground: Color {
        Color.primary.opacity(scheme == .dark ? 0.040 : 0.038)
    }

    private func providerRow(_ provider: Provider) -> some View {
        let expanded = editingID == provider.id
        let ready = providerIsReady(provider)
        return HStack(spacing: 10) {
            Circle()
                .fill(ready ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(provider.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    // One badge per row: "Free" states the more useful fact
                    // (template rows are custom too — still deletable).
                    if provider.freeTemplate != nil {
                        providerBadge("Free", tint: .green)
                    } else if !provider.isPreset {
                        providerBadge("Custom", tint: nil)
                    }
                }
                Text(providerSubtitle(provider))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary.opacity(0.6))
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(expanded ? Color.primary.opacity(0.03) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { toggleEditor(provider.id) }
        .contextMenu {
            if store.canRemove(provider.id) {
                Button("Remove Provider…", role: .destructive) {
                    providerPendingDeletion = provider.id
                }
            }
        }
    }

    /// Gray "Custom" / green "Free" chip beside the provider name.
    private func providerBadge(_ text: String, tint: Color?) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .textCase(.uppercase)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                (tint ?? Color.primary).opacity(tint == nil ? 0.07 : 0.14),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
    }

    private var addProviderRow: some View {
        HStack {
            Menu {
                Button("Custom…") {
                    let id = store.addCustom()
                    keyDraft = ""
                    editingID = id
                }
                Section("Subscriptions") {
                    Button(ProviderStore.codexAppServerProviderName) {
                        let id = store.addCodexAppServer()
                        keyDraft = ""
                        editingID = id
                        if store.codexAppServerStatus == .unknown {
                            Task { await store.refreshCodexAppServer(includeModels: true) }
                        }
                    }
                    .disabled(store.hasCodexAppServer)
                    Button(ProviderStore.openCodeProviderName) {
                        let id = store.addOpenCode()
                        keyDraft = ""
                        editingID = id
                        if store.openCodeStatus == .unknown {
                            Task { await store.refreshOpenCode() }
                        }
                    }
                    .disabled(store.hasOpenCode)
                    Button(ProviderStore.claudeCodeProviderName) {
                        let id = store.addClaudeCode()
                        keyDraft = ""
                        editingID = id
                        if store.claudeCodeStatus == .unknown {
                            Task { await store.refreshClaudeCode() }
                        }
                    }
                    .disabled(store.hasClaudeCode)
                }
                Section("APIs") {
                    Button("OpenAI") {
                        let id = store.addOpenAI()
                        keyDraft = store.key(for: id)
                        editingID = id
                    }
                    .disabled(store.hasOpenAI)
                    Button("OpenRouter") {
                        let id = store.addOpenRouter()
                        keyDraft = store.key(for: id)
                        editingID = id
                    }
                    .disabled(store.hasOpenRouter)
                }
                Section("Local") {
                    Button("Ollama (local)") {
                        let id = store.addOllama()
                        keyDraft = store.key(for: id)
                        editingID = id
                    }
                    .disabled(store.hasOllama)
                }
                // A nested Menu renders as a submenu that opens on hover.
                Menu("Free Tiers") {
                    ForEach(FreeProviderTemplate.all) { template in
                        Button(template.name) {
                            let id = store.addTemplate(template)
                            keyDraft = ""
                            editingID = id
                        }
                    }
                    Divider()
                    Button("More free APIs…") {
                        NSWorkspace.shared.open(FreeProviderTemplate.directoryURL)
                    }
                }
            } label: {
                Text("Add Provider…")
            }
            .fixedSize()
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    /// Green-dot law (delta 5): identical predicate to `configuredProviders`, so a
    /// green row here is exactly a row the panel's switcher offers.
    private func providerIsReady(_ provider: Provider) -> Bool {
        store.isConfigured(provider)
    }

    private func providerSubtitle(_ provider: Provider) -> String {
        if provider.kind == .legacyChatGPT { return "Removed" }
        if provider.kind == .codexAppServer {
            switch store.codexAppServerStatus {
            case .unknown: return "Not checked"
            case .checking: return "Checking installed Codex…"
            case .ready(let email, let plan):
                let detail = [email, plan].compactMap { $0 }.joined(separator: " · ")
                return detail.isEmpty ? "Installed Codex · signed in" : "Installed Codex · \(detail)"
            case .missing: return "Codex not found · install it yourself"
            case .notSignedIn: return "Codex installed · run codex login"
            case .failed: return "Codex app-server unavailable"
            }
        }
        if provider.kind == .openCode {
            switch store.openCodeStatus {
            case .unknown: return "Not checked"
            case .checking: return "Checking installed OpenCode…"
            case .ready(let count): return "Installed OpenCode · \(count) model\(count == 1 ? "" : "s")"
            case .missing: return "OpenCode not found · install it yourself"
            case .notSignedIn: return "OpenCode installed · run opencode auth login"
            case .failed: return "OpenCode unavailable"
            }
        }
        if provider.kind == .claudeCode {
            switch store.claudeCodeStatus {
            case .unknown: return "Not checked"
            case .checking: return "Checking installed Claude Code…"
            case .ready(let detail): return detail.map { "Installed Claude Code · \($0)" } ?? "Installed Claude Code · signed in"
            case .missing: return "Claude Code not found · install it yourself"
            case .notSignedIn: return "Claude Code installed · run claude to sign in"
            case .failed: return "Claude Code unavailable"
            }
        }
        let host = URL(string: provider.baseURL)?.host ?? provider.baseURL
        let isLocal = ["localhost", "127.0.0.1"].contains(host)
        guard store.isConfigured(provider) else {
            if provider.baseURL.isEmpty { return "Not set up" }
            // A local server needs no key, so "Needs API key" would send the user
            // looking for one that doesn't exist — it needs a model list instead.
            return isLocal ? "\(host) · no models fetched" : "Needs API key"
        }
        var parts = [host.isEmpty ? provider.baseURL : host]
        let count = store.knownModels[provider.id]?.count ?? 0
        if count > 0 {
            parts.append("\(count) model\(count == 1 ? "" : "s")")
        }
        if isLocal, store.key(for: provider.id).isEmpty {
            parts.append("no key needed")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Inline provider editor (7b)

    private func toggleEditor(_ id: UUID) {
        if editingID == id {
            collapseEditor()
        } else {
            // Drafts commit as they're typed (scoped to the expanded row), so
            // switching rows only has to reload the draft for the new one.
            keyDraft = store.key(for: id)
            editingID = id
            if store.providers.first(where: { $0.id == id })?.kind == .codexAppServer,
               store.codexAppServerStatus == .unknown {
                Task { await store.refreshCodexAppServer(includeModels: true) }
            }
            if store.providers.first(where: { $0.id == id })?.kind == .openCode,
               store.openCodeStatus == .unknown {
                Task { await store.refreshOpenCode() }
            }
            if store.providers.first(where: { $0.id == id })?.kind == .claudeCode,
               store.claudeCodeStatus == .unknown {
                Task { await store.refreshClaudeCode() }
            }
        }
    }

    private func collapseEditor() {
        editingID = nil
        keyDraft = ""
    }

    /// The disclosed block under a row: a quaternary well band spanning the card,
    /// hairline top and bottom.
    @ViewBuilder
    private func editorBand(_ provider: Provider) -> some View {
        let index = store.providers.firstIndex { $0.id == provider.id }
        VStack(alignment: .leading, spacing: 8) {
            if provider.kind == .codexAppServer {
                codexAppServerRows
            } else if provider.kind == .openCode {
                openCodeRows
            } else if provider.kind == .claudeCode {
                claudeCodeRows
            } else if let index {
                if let template = FreeProviderTemplate.named(provider.freeTemplate) {
                    freeTierNotice(template)
                }
                if !provider.isPreset {
                    editorField("Name") {
                        TextField("", text: $store.providers[index].name)
                    }
                }
                editorField("Base URL") {
                    TextField("", text: $store.providers[index].baseURL)
                        .help("Include /v1 where the provider requires it; local servers (Ollama, LM Studio) need no key.")
                }
                editorField("API Key") {
                    SecureField("", text: $keyDraft)
                        .onChange(of: keyDraft) { _, newValue in
                            store.setKey(newValue, for: provider.id)
                        }
                }
                if !provider.isPreset {
                    pdfPassThroughRow(provider)
                }
            }
            modelRow(for: provider)
            Text("Used when this provider is picked for the first time; after that the pill remembers your last model per provider.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = store.modelFetchErrors[provider.id] {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            capabilityRows(provider)
            if store.canRemove(provider.id) {
                Button("Remove Provider…", role: .destructive) {
                    providerPendingDeletion = provider.id
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .top) { Divider().opacity(0.7) }
        .overlay(alignment: .bottom) { Divider().opacity(0.7) }
    }

    /// The template row's slice of the free-APIs guide, stated where the key
    /// gets pasted: where to create one, plus the template's single caveat.
    /// Static facts only — limits and model lists rot, so they stay upstream
    /// (the Add Provider menu links the full catalog).
    private func freeTierNotice(_ template: FreeProviderTemplate) -> some View {
        let caveat = template.note.map { " — \($0)" } ?? ""
        return Text(.init("Free tier · [Get an API key](\(template.keyURL))\(caveat). Paste it below, then fetch the model list with ↻."))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Custom endpoints only: whether PDFs go over the wire as native `file`
    /// content parts. Endpoint-level, not per-model — the question it answers is
    /// "does this proxy forward file parts at all"; per-model refusals are
    /// handled by the exceptions below.
    private func pdfPassThroughRow(_ provider: Provider) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Send PDFs directly")
                    .font(.system(size: 12.5))
                Text("Sends the original PDF as a file content part instead of extracted text. Turn on only if this endpoint accepts file input — many proxies reject or strip it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { store.pdfPassThrough[provider.id] == true },
                set: { store.pdfPassThrough[provider.id] = $0 ? true : nil }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    /// The exception-based half of the capability design: a static one-liner
    /// saying where this provider's answers come from, plus ONLY the models with
    /// recorded deviations — never a table of the whole catalog.
    @ViewBuilder
    private func capabilityRows(_ provider: Provider) -> some View {
        Text(capabilityNotice(provider))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        let exceptions = (store.capabilityExceptions[provider.id] ?? [:]).sorted { $0.key < $1.key }
        if !exceptions.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("Attachment exceptions")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(exceptions, id: \.key) { model, exception in
                    HStack(spacing: 6) {
                        Text(model)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(Self.exceptionLabel(exception))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button {
                            store.clearCapabilityException(providerID: provider.id, model: model)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Clear — HipShot will try again on the next send")
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func capabilityNotice(_ provider: Provider) -> String {
        switch provider.kind {
        case .codexAppServer:
            return "Images are sent to the model; PDFs go as extracted text (this route has no file upload)."
        case .openCode:
            return "Text only for now: images are not sent through OpenCode, and PDFs go as extracted text."
        case .claudeCode:
            return "Text only for now: images are not sent through Claude Code, and PDFs go as extracted text."
        case .legacyChatGPT:
            return ""
        case .openAICompatible:
            if provider.isPreset, provider.baseURL.contains("api.openai.com") {
                return "Images and PDFs are sent to the model directly; one that rejects them shows an explicit error."
            }
            if provider.isPreset, provider.baseURL.contains("openrouter.ai") {
                return "Image and PDF support is detected per model from OpenRouter's catalog."
            }
            if provider.isPreset {
                return "Image support is detected per model from Ollama; PDFs are sent as extracted text."
            }
            return "Images are sent optimistically — a model that rejects them shows an explicit error and is remembered below."
        }
    }

    private static func exceptionLabel(_ exception: CapabilityException) -> String {
        var refusals: [String] = []
        if exception.images == false { refusals.append("no images") }
        if exception.files == false { refusals.append("no direct PDFs") }
        let source = exception.source == .learned ? "recorded" : "manual"
        return "\(refusals.joined(separator: ", ")) · \(source)"
    }

    /// Label left, 230pt field right — the Form's own label/value row can't be
    /// used here because the band sits inside a single full-bleed list row.
    private func editorField<Content: View>(_ label: String, @ViewBuilder _ field: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 12.5))
            Spacer(minLength: 8)
            // The width has to be pinned on a CONTAINER, not the control: a
            // grouped Form lays a bare TextField out as its own label/value row
            // and sizes it from the text, ignoring `.frame` on the field itself.
            HStack(spacing: 0) {
                field()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
            }
            .frame(width: 230)
            .fixedSize()
        }
    }

    /// Local OpenCode bridge (OpenCode Go models). Installation and login belong
    /// to OpenCode; HipShot only starts `opencode acp`.
    @ViewBuilder
    private var openCodeRows: some View {
        editorField("OpenCode path") {
            HStack(spacing: 6) {
                TextField("Auto-detect", text: $openCodeExecutablePath)
                    .help("Leave empty to auto-detect, or enter the path `which opencode` prints in Terminal.")
                    .onChange(of: openCodeExecutablePath) { _, _ in
                        store.invalidateOpenCode()
                    }
                Button("Locate…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.showsHiddenFiles = true
                    panel.message = "Select the opencode executable (the path `which opencode` prints in Terminal)."
                    if panel.runModal() == .OK, let url = panel.url {
                        openCodeExecutablePath = url.path
                    }
                }
            }
        }
        HStack(spacing: 8) {
            switch store.openCodeStatus {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Starting opencode and checking its models…").foregroundStyle(.secondary)
            case .ready(let count):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("\(count) OpenCode model\(count == 1 ? "" : "s") available")
            case .missing:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                Text("OpenCode not found — run `which opencode` in Terminal and paste the result above, or click Locate…")
                    .lineLimit(3)
            case .notSignedIn:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("No models in the groups you turned on — for Go, run `opencode auth login` in Terminal").lineLimit(2)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).lineLimit(2)
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                Text("Not checked yet").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Check Again") { Task { await store.refreshOpenCode() } }
                .disabled(store.openCodeStatus == .checking)
        }
        .font(.caption)

        editorField("Models") {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Free models", isOn: $openCodeFreeModels)
                Toggle("Go models", isOn: $openCodeGoModels)
                Toggle("Paid models", isOn: $openCodePaidModels)
            }
            .toggleStyle(.checkbox)
            // The list is filtered when OpenCode is checked, so re-check.
            .onChange(of: openCodeGoModels) { _, _ in Task { await store.refreshOpenCode() } }
            .onChange(of: openCodeFreeModels) { _, _ in Task { await store.refreshOpenCode() } }
            .onChange(of: openCodePaidModels) { _, _ in Task { await store.refreshOpenCode() } }
        }

        Label {
            Text("You must install and maintain OpenCode yourself and sign in with `opencode auth login`. HipShot does not install OpenCode or copy its credentials; it only starts your local `opencode acp` process.")
        } icon: {
            Image(systemName: "info.circle.fill")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        Text("Chat-only safety: HipShot switches OpenCode to a built-in agent that denies every tool except web search (shell, files and page fetching stay off) and refuses any request the agent makes of HipShot. If that switch is not confirmed, the message is blocked instead of sent. Your OpenCode config is not modified.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Text("Web search: OpenCode's own search, switched by the globe in the chat input. It only searches (it can't open pages), and the engine choice in Settings → Providers → Web Search doesn't apply to this provider.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Local Claude Code bridge. Installation and sign-in belong to Claude Code;
    /// HipShot only starts `claude -p` with every tool switched off.
    @ViewBuilder
    private var claudeCodeRows: some View {
        editorField("Claude Code path") {
            HStack(spacing: 6) {
                TextField("Auto-detect", text: $claudeCodeExecutablePath)
                    .help("Leave empty to auto-detect, or enter the path `which claude` prints in Terminal.")
                    .onChange(of: claudeCodeExecutablePath) { _, _ in
                        store.invalidateClaudeCode()
                    }
                Button("Locate…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.showsHiddenFiles = true
                    panel.message = "Select the claude executable (the path `which claude` prints in Terminal)."
                    if panel.runModal() == .OK, let url = panel.url {
                        claudeCodeExecutablePath = url.path
                    }
                }
            }
        }
        HStack(spacing: 8) {
            switch store.claudeCodeStatus {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking Claude Code's sign-in…").foregroundStyle(.secondary)
            case .ready(let detail):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(detail.map { "Signed in · \($0)" } ?? "Signed in")
            case .missing:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                Text("Claude Code not found — run `which claude` in Terminal and paste the result above, or click Locate…")
                    .lineLimit(3)
            case .notSignedIn:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("Not signed in — run `claude` in Terminal and sign in").lineLimit(2)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).lineLimit(2)
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                Text("Not checked yet").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Check Again") { Task { await store.refreshClaudeCode() } }
                .disabled(store.claudeCodeStatus == .checking)
        }
        .font(.caption)

        editorField("Models") {
            Toggle("Prefer Latest Models", isOn: $claudeCodePrefersLatestModels)
                .toggleStyle(.checkbox)
                .help("On: Sonnet, Opus, Fable and Haiku, each always the newest version. Off: every model version your Claude Code offers, by full name.")
                .onChange(of: claudeCodePrefersLatestModels) { _, _ in
                    Task { await store.reloadClaudeCodeModels() }
                }
        }

        Label {
            Text("You must install and maintain Claude Code yourself and sign in by running `claude` in Terminal. HipShot does not install Claude Code or copy its credentials; it only starts your local `claude` in its non-interactive mode, and replies count toward your Claude plan's usage.")
        } icon: {
            Image(systemName: "info.circle.fill")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        Text("Chat-only safety: HipShot starts Claude Code with every tool switched off except web search (shell, files and page fetching stay off), and without your hooks, plugins or MCP servers. If Claude Code reports any other tool, the message is stopped. Nothing is saved to your Claude Code history.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Text("Web search: Claude Code's own search, switched by the globe in the chat input. It only searches (it can't open pages), and the engine choice in Settings → Providers → Web Search doesn't apply to this provider.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Local Codex bridge. Authentication and installation belong to Codex, not
    /// HipShot, so there is deliberately no install or sign-in button here.
    @ViewBuilder
    private var codexAppServerRows: some View {
        editorField("Codex path") {
            HStack(spacing: 6) {
                TextField("Auto-detect", text: $codexExecutablePath)
                    .help("Leave empty to auto-detect (HipShot checks common install locations, then asks your login shell), or enter the path `which codex` prints in Terminal.")
                    .onChange(of: codexExecutablePath) { _, _ in
                        // Not just a status reset: this also bumps the generation so a
                        // check already running against the OLD path cannot publish
                        // over this, and clears the once-per-launch auto-fetch flag so
                        // the switcher will actually re-probe the corrected path.
                        store.invalidateCodexAppServer()
                    }
                Button("Locate…") { locateCodexExecutable() }
                    .help("Choose the codex executable — the file `which codex` points at.")
            }
        }
        HStack(spacing: 8) {
            switch store.codexAppServerStatus {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Starting codex app-server and checking the account…")
                    .foregroundStyle(.secondary)
            case .ready(let email, let plan):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                let detail = [email, plan].compactMap { $0 }.joined(separator: " · ")
                Text(detail.isEmpty ? "Signed in with ChatGPT" : detail)
            case .missing:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                // The user's next question is always "then what path do I enter?"
                // — answer it here, where the field is.
                Text("Codex not found — run `which codex` in Terminal and paste the result above, or click Locate…")
                    .lineLimit(3)
            case .notSignedIn:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("Codex is not signed in with ChatGPT")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text(message).lineLimit(2)
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                Text("Not checked yet").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Check Again") {
                Task { await store.refreshCodexAppServer(includeModels: true) }
            }
            .disabled(store.codexAppServerStatus == .checking)
        }
        .font(.caption)

        Label {
            Text("You must install and maintain Codex yourself, then run `codex login` in Terminal. HipShot does not install Codex or copy its credentials; it only starts your local `codex app-server` process. The app-server protocol is experimental, so a Codex update may occasionally be required.")
        } icon: {
            Image(systemName: "info.circle.fill")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        Text("Chat-only safety: HipShot requests ephemeral read-only threads with approval policy Never, and launches Codex with shell/exec, MCP, plugins/connectors, subagents, and other machine tools disabled. Managed Codex policy may override client settings, so app-server remains a local process you should trust and maintain.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        Text("Web search: Codex runs its own web search, switched by the globe in the chat input. The engine choice and round cap in Settings → Providers → Web Search don't apply to this provider.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// File-picker alternative to typing a path — for the user who has codex
    /// installed somewhere auto-detect missed and doesn't live in a terminal.
    private func locateCodexExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // codex usually lives in a hidden directory (~/.nvm, ~/.local, /usr/local).
        panel.showsHiddenFiles = true
        panel.message = "Select the codex executable (the path `which codex` prints in Terminal)."
        let current = codexExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            // Assigning the binding runs the field's onChange, which invalidates
            // the cached status and re-arms the on-demand check.
            codexExecutablePath = url.path
        }
    }

    // MARK: - Web Search

    /// Settings card under the providers list (formerly its own tab).
    private var webSearchSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Web Search")
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.4)
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
            VStack(spacing: 0) {
                HStack {
                    Text("Web access available to the model")
                    Spacer(minLength: 8)
                    Toggle("", isOn: $webEnabled).labelsHidden()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                Divider().padding(.leading, 14).opacity(0.7)
                HStack {
                    Text("Search engine")
                    Spacer(minLength: 8)
                    Picker("", selection: $searchEngine) {
                        ForEach(SearchEngineChoice.allCases) { choice in
                            Text(choice.label).tag(choice.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                if let account = SearchEngineChoice(rawValue: searchEngine)?.apiKeyAccount {
                    Divider().padding(.leading, 14).opacity(0.7)
                    SecureField("Search API Key", text: $searchKeyDraft)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .onChange(of: searchKeyDraft) { _, newValue in
                            SecretStore.set(newValue, account: account)
                        }
                }
            }
            .background(
                formCardBackground,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text("The model decides when to search (max 5 tool rounds).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
                .help("web_search + fetch_url tools. Provider-native uses OpenRouter's server-side plugin and only applies when OpenRouter is the active provider; other choices fall back to DuckDuckGo with a visible notice.")
        }
    }

    // MARK: - Commands

    // Real editors (4e): prompts leave the Form's label/value pattern — a
    // vertical-axis TextField rendered the template as a right-aligned trailing
    // "value" that grew with content. Fixed-height TextEditors in quaternary
    // wells scroll their own text; the Form scrolls the page.
    private var commandsTab: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    editorWell {
                        TextEditor(text: $systemPromptDraft)
                            .font(.system(size: 12))
                            .scrollContentBackground(.hidden)
                            .frame(height: 148)
                    }
                    Button("Reset to Default") {
                        systemPromptDraft = ChatStore.defaultSystemPrompt
                    }
                    .disabled(systemPromptDraft == ChatStore.defaultSystemPrompt)
                }
                .onChange(of: systemPromptDraft) { _, newValue in
                    UserDefaults.standard.set(newValue, forKey: "systemPrompt")
                }
            } header: {
                Text("System Prompt")
            } footer: {
                Text("Sent with every conversation. The default teaches the model HipShot's pasteable-block format; clear it to send no system prompt.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Content the model wraps in <pasteable title=\"…\"> … </pasteable> tags is rendered as a copyable card in the transcript.")
            }
            Section {
                ForEach($shortcutStore.shortcuts) { $shortcut in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 2) {
                            Text("/")
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                            TextField("name", text: $shortcut.name)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, weight: .medium))
                                .focused($focusedCommandName, equals: shortcut.id)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                                )
                                .frame(width: 140)
                            Spacer()
                            Button(role: .destructive) {
                                shortcutStore.remove(id: shortcut.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Delete command")
                        }
                        editorWell {
                            TextEditor(text: $shortcut.template)
                                .font(.system(size: 12))
                                .scrollContentBackground(.hidden)
                                .frame(height: 56)
                                .overlay(alignment: .topLeading) {
                                    if shortcut.template.isEmpty {
                                        Text("Prompt template — {input} marks where your text goes")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.tertiary)
                                            .padding(.leading, 5)
                                            .allowsHitTesting(false)
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Button("Add Command…") {
                    shortcutStore.add()
                    // Focus lands after the new row exists in the hierarchy.
                    let newID = shortcutStore.shortcuts.last?.id
                    DispatchQueue.main.async { focusedCommandName = newID }
                }
            } footer: {
                Text("Type “/name your text” in the chat field.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The compact form is shown in the transcript; the expanded template is what the model receives.")
            }
        }
    }

    // MARK: - Terminal

    private var terminalTab: some View {
        Form {
            Section {
                Toggle("Enable terminal mode", isOn: $terminalEnabled)
            } header: {
                Text("Terminal")
            } footer: {
                Text("Adds a terminal button to the panel's header (⇧⌘T). Each session is your login shell, so Claude Code, Codex and any other command-line program run as they would in Terminal.app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The shell runs with your own privileges, exactly like Terminal.app. HipShot stores nothing it prints.")
            }
            Section {
                Toggle("Open new tabs in the current folder", isOn: $terminalNewTabInCurrentFolder)
                Toggle("Use quick start", isOn: $terminalQuickStartMode)
                if terminalQuickStartMode {
                    TextField("Programs", text: $terminalQuickStarts, prompt: Text("claude, codex, opencode"))
                }
            } header: {
                Text("New Terminals")
            } footer: {
                Text(terminalQuickStartMode
                     ? "A new terminal asks for a folder, then starts a shell or one of the programs above, typed into it for you."
                     : (terminalNewTabInCurrentFolder
                        ? "A new tab opens a plain shell in the folder the current tab is in."
                        : "A new terminal opens a plain shell in your home folder, like opening Terminal on macOS."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Quick start only types the program's name into a new shell, so it works for any program on your PATH.")
            }
            Section {
                TextField("Shell", text: $terminalShell, prompt: Text("Default (your login shell)"))
                Stepper(value: $terminalFontSize, in: 9...24, step: 1) {
                    Text("Font size: \(Int(terminalFontSize)) pt").monospacedDigit()
                }
                .onChange(of: terminalFontSize) { _, _ in TerminalSessionStore.shared.applyFontSize() }
            } header: {
                Text("Appearance")
            } footer: {
                Text("The shell applies to new terminals.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Leave the shell empty to use your login shell ($SHELL).")
            }
        }
    }

    /// Quaternary well the fixed-height prompt editors sit in.
    private func editorWell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
    }

    // MARK: - Shortcuts

    private var shortcutsTab: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Toggle HipShot:", name: .toggleHipShot)
            } header: {
                Text("System-wide")
            } footer: {
                Text("Works from any app. If ⌥Space is taken by another app, unbind it there or record a different shortcut.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                ForEach([AppShortcut.newChat, .selector, .pin, .expand, .biggerText, .smallerText, .toggleBlur]) { item in
                    ShortcutRecorder(item: item)
                }
            } header: {
                Text("Global")
            } footer: {
                Text("These work in both chat and terminal mode. Chat and terminal text sizes are kept separately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                ForEach([AppShortcut.toggleTerminal, .toggleAgents, .previousTab, .nextTab]) { item in
                    ShortcutRecorder(item: item)
                }
            } header: {
                Text("Navigation")
            } footer: {
                Text("Previous / next step through terminal tabs in terminal mode, and your chat history in chat mode. ⌥⌘← and ⌥⌘→ always work too.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                ForEach([AppShortcut.history, .send, .editor, .copyResponse, .editPrompt, .retry,
                         .find, .findNext, .findPrevious]) { item in
                    ShortcutRecorder(item: item)
                }
            } header: {
                Text("Chat")
            }
            Section {
                ForEach([AppShortcut.newTab, .closeTab, .nextProject]) { item in
                    ShortcutRecorder(item: item)
                }
            } header: {
                Text("Terminal")
            } footer: {
                Text("These work while the panel is focused. Clear a field to turn its shortcut off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Helpers

    /// Default model for the EDITED provider — never the selected one. Settings
    /// no longer has a selection to piggyback on (delta 5).
    private func modelRow(for provider: Provider) -> some View {
        let id = provider.id
        let models = store.knownModels[id] ?? []
        return editorField("Default model") {
            HStack(spacing: 6) {
                TextField("", text: Binding(
                    get: { store.rememberedModel(id) },
                    set: { store.setModel($0, for: id) }
                ))
                Menu {
                    ForEach(models, id: \.self) { model in
                        Button(model) { store.setModel(model, for: id) }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden) // the label IS the indicator
                .fixedSize()
                .disabled(models.isEmpty)
                .help(models.isEmpty ? "Fetch the model list first" : "Pick from fetched models")
                Button {
                    Task { await store.fetchModels(for: id) }
                } label: {
                    if store.isFetching(id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .fixedSize()
                .help("Fetch model list from the provider")
            }
        }
    }

    private func currentSearchKey() -> String {
        guard let account = SearchEngineChoice(rawValue: searchEngine)?.apiKeyAccount else { return "" }
        return SecretStore.get(account: account) ?? ""
    }
}

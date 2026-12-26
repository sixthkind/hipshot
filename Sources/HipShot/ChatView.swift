import SwiftUI

extension Notification.Name {
    static let hipshotOpenSettings = Notification.Name("HipShotOpenSettings")
    /// Posted by FloatingPanel when ⌘V carries files/an image to attach.
    static let hipshotAttachPasteboard = Notification.Name("HipShotAttachPasteboard")
}

/// The "Glass" panel: translucent rounded shell, header chrome as overlay pills
/// the transcript scrolls under, and a floating capsule input at the bottom.
///
/// Performance shape (do not regress): typing state lives entirely inside
/// ComposerView, so keystrokes never invalidate the transcript; transcript rows
/// are Equatable-gated so streaming ticks re-render only the active row.
struct ChatView: View {
    @ObservedObject var state: PanelState
    @ObservedObject var store: ChatStore
    @ObservedObject var providerStore: ProviderStore
    @ObservedObject var shortcutStore: ShortcutStore
    @ObservedObject var terminals = TerminalSessionStore.shared
    var onClose: () -> Void
    /// Reports the natural content height while the chat is empty, so the panel
    /// can shrink to just chrome + input.
    var onCompactHeightChange: (CGFloat) -> Void = { _ in }
    /// Notch style, once the chat has messages: the content height the chat
    /// wants (transcript + composer), so the panel can grow with the reply
    /// instead of jumping to full height. `nil` means "fill the maximum" — the
    /// large editor is open and needs the room.
    var onFitHeightChange: (CGFloat?) -> Void = { _ in }

    @State private var composerModel = ComposerModel()
    @State private var draftEditorShown = false
    @State private var dropTargeted = false
    @State private var historyShown = false
    @State private var modelPillHovered = false
    @State private var projectPillHovered = false
    @State private var projectsShown = false
    /// ⌘[ / ⌘]: the title of the chat just stepped to, shown briefly at the top.
    @State private var stepTitle: String?
    @State private var stepTitleTask: Task<Void, Never>?
    /// ⌘C: the reply whose Copy button shows "Copied" for a moment.
    @State private var copyFlashID: UUID?
    /// 7c switcher popover — the pill shows a pressed state while it's open.
    @State private var switcherShown = false
    @State private var actionPillHovered = false
    @State private var transcriptWidth: CGFloat = 680
    /// Width of the header pills row — the model pill caps at 46% of it (4a).
    @State private var headerWidth: CGFloat = 680
    /// Streaming follows the bottom only while the user is there; an upward
    /// scroll disengages so streaming never yanks the view.
    @State private var pinnedToBottom = true
    @State private var showNewMessagesPill = false
    // ⌘F find-in-chat. Hits are counted over DISPLAYED text and painted in
    // place (Find.swift); the transcript scrolls to the matched characters, not
    // to the message. Only rows that contain a hit get a MessageFind, so every
    // other row stays Equatable-gated while the query is typed, and highlights
    // add only .backgroundColor — never a re-measure (see SelectableText).
    @State private var findShown = false
    @State private var findQuery = ""
    @State private var findIndex = 0
    @State private var findFocusBump = 0
    /// 5d: a restored conversation arrives as ONE group once the panel has begun
    /// growing — no per-row stagger, this is a restore, not new content. False
    /// only for the frame or two between the restore and its reveal.
    @State private var transcriptRevealed = true
    /// Latest measured transcript and composer heights, for the notch style's
    /// grow-with-content sizing. A class on purpose: a measurement lands on
    /// every streamed line and must not re-evaluate body.
    @State private var fitBox = FitBox()
    @AppStorage(AppDefaults.terminalEnabledKey) private var terminalEnabled = AppDefaults.terminalEnabledDefault
    @AppStorage(AgentMonitor.enabledKey) private var agentsEnabled = true
    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    /// ⌘+ / ⌘−. Reaches the transcript and composer as `chatScale`.
    @AppStorage(TextSize.chatKey) private var chatFontSize = TextSize.chatDefault
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color { Theme.color(accentHex) }

    /// Notch panel style (Settings › Appearance): a black island hanging from
    /// the notch instead of the glass window. Same content either way.
    private var notchStyle: Bool { state.notchInset > 0 }

    var body: some View {
        // Exactly the window's size, whatever the content asks for: content too
        // wide to compress (a table, display math, an unbreakable line) is
        // clipped inside the outline instead of widening the chat past its
        // window. In the notch style that overflow showed as the island
        // snapping outward when its open animation ended.
        ExactProposalLayout {
            VStack(spacing: 0) {
                mainContent
                if state.mode == .chat, store.messages.isEmpty, !draftEditorShown {
                    Spacer(minLength: 0)
                }
            }
            // Notch style: keep the camera strip empty, and keep content out of the
            // shoulders that flare into the menu bar.
            .padding(.top, state.notchInset)
            .padding(.horizontal, notchStyle ? NotchOutline.shoulder : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            if notchStyle {
                Color.black
            } else {
                PanelGlassBackground()
            }
        }
        .overlay(alignment: .top) {
            if notchStyle { notchBand }
        }
        .overlay(alignment: .top) { stepTitleBanner }
        .clipShape(PanelOutline(notch: notchStyle))
        .overlay {
            if !notchStyle {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Theme.panelBorder(dark: scheme == .dark), lineWidth: 0.5)
            }
        }
        .overlay {
            if dropTargeted {
                if notchStyle {
                    NotchPanelShape()
                        .stroke(accent, lineWidth: 3)
                        .background(accent.opacity(0.08), in: NotchPanelShape())
                        .allowsHitTesting(false)
                } else {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(accent, lineWidth: 3)
                        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .allowsHitTesting(false)
                }
            }
        }
        // The island is black whatever the system appearance: dark text
        // styling keeps it readable.
        .environment(\.colorScheme, notchStyle ? .dark : scheme)
        .environment(\.islandStyle, notchStyle)
        // No SwiftUI min frame here: the window enforces minimums (PanelController
        // windowWillResize). A root larger than the window would render CENTERED
        // in it, clipping the pills and composer off the top/bottom edges.
        // AppKit drop target, NOT `.dropDestination(for: URL.self)`: the
        // screenshot thumbnail's drag carries a file PROMISE, no URL — see
        // PanelDrop.swift. Guarded by --smoke-drop.
        .background { PanelDropCatcher(targeted: $dropTargeted, model: composerModel) }
        // Esc belongs to the program in the terminal (it interrupts, closes
        // dialogs); only an empty terminal mode lets it close the panel.
        // Split out: one more modifier in this chain is past what the type
        // checker will solve in reasonable time.
        .modifier(ChatKeyActions(
            state: state, store: store,
            onCopy: copyLatestResponse, onEditPrompt: editLastPrompt, onStepTitle: showStepTitle
        ))
        // ⌘M: the header's left selector for the current mode.
        .onChange(of: state.selectorRequest) { _, _ in
            if state.mode == .terminal {
                projectsShown.toggle()
            } else if state.mode == .agents {
                stepAgentPeriod()
            } else {
                switcherShown.toggle()
            }
        }
        .onExitCommand { if !(state.mode == .terminal && terminals.active != nil && !terminals.showingPicker) { onClose() } }
        .onChange(of: state.mode) { _, _ in reportFit() }
        // While the history popover is key, ITS ⌘F wins (popovers get their own
        // window), which is what "⌘F in history searches the histories" means.
        .keyCommand(for: .find) { toggleFind() }
        .onChange(of: draftEditorShown) { _, shown in
            // The editor needs real height even when the chat is empty; the
            // compact preference resumes reporting when the editor closes.
            if store.messages.isEmpty, shown {
                onCompactHeightChange(440)
            }
            reportFit()
        }
        // Lives on the root, not in transcriptZone: restoring into an EMPTY panel
        // builds that subtree fresh, and .onChange never fires on first appearance.
        .onChange(of: store.restoreTick) { _, _ in revealRestoredTranscript() }
    }

    /// Hide, let one layout pass land (that's where the transcript pre-scrolls to
    /// the bottom), then bring it in as a group ~60ms into the panel's growth so
    /// text never pops in mid-resize.
    private func revealRestoredTranscript() {
        let intoEmptyPanel = store.restoredIntoEmptyPanel
        transcriptRevealed = false
        let delay = reduceMotion || !intoEmptyPanel ? 0.016 : 0.06
        let reveal = reduceMotion || !intoEmptyPanel ? 0.15 : 0.2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            withAnimation(.easeOut(duration: reveal)) { transcriptRevealed = true }
        }
    }

    /// The window-drag surface behind the pills. The notch style is pinned to
    /// the notch, so it has none.
    @ViewBuilder
    private var dragStrip: some View {
        if !notchStyle { WindowDragStrip() }
    }

    /// The turn is running and its reply has no text yet: the waiting row is up.
    private var awaitingReply: Bool {
        store.isStreaming && store.messages.last(where: { $0.role == .assistant })?.text.isEmpty == true
    }

    /// Tells the panel how tall the chat wants to be (notch style, with
    /// messages). The large editor fills the maximum, so it asks for `nil`.
    private func reportFit() {
        guard notchStyle, !store.messages.isEmpty || state.mode != .chat else { return }
        if draftEditorShown || state.mode != .chat {
            onFitHeightChange(nil)
        } else if fitBox.transcript > 0, fitBox.composer > 0 {
            onFitHeightChange(fitBox.transcript + fitBox.composer)
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch state.mode {
        case .terminal: terminalContent
        case .agents: agentsContent
        case .chat: chatContent.environment(\.chatScale, TextSize.chatScale(chatFontSize))
        }
    }

    private var agentsContent: some View {
        VStack(spacing: 0) {
            if !notchStyle {
                pillsRow
                    .padding(12)
                    .background(dragStrip)
            }
            AgentsModeView(period: $state.agentPeriod)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stepAgentPeriod() {
        let periods = AgentPeriod.allCases
        let index = periods.firstIndex(of: state.agentPeriod) ?? 0
        state.agentPeriod = periods[(index + 1) % periods.count]
    }

    private var terminalContent: some View {
        VStack(spacing: 0) {
            if !notchStyle {
                pillsRow
                    .padding(12)
                    .background(dragStrip)
            }
            if !terminals.sessions.isEmpty {
                TerminalTabBar(
                    store: terminals,
                    notchStyle: notchStyle,
                    onSelect: { terminals.select($0); state.focusBump += 1 },
                    onClose: { closeTerminalTab($0) },
                    onNew: { terminals.newSession(); state.focusBump += 1 }
                )
            }
            TerminalModeView(
                store: terminals,
                notchStyle: notchStyle,
                focusBump: state.focusBump,
                onFocusRequest: { state.focusBump += 1 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Closes a tab; closing the last one of all (every project) leaves
    /// terminal mode. A project's own last tab only closes that project.
    private func closeTerminalTab(_ session: TerminalSession) {
        // Leave terminal mode BEFORE the last session goes: an empty terminal
        // mode would start a fresh shell for itself.
        if terminals.isLastSession(session) {
            state.mode = .chat
            terminals.close(session)
        } else {
            terminals.close(session)
            state.focusBump += 1
        }
    }

    private var chatContent: some View {
        VStack(spacing: 0) {
            // The ⌘D editor keeps the header pills visible (4d); only the
            // transcript hides while it's open. Notch style: the pills live
            // in the band beside the notch instead.
            if store.messages.isEmpty || draftEditorShown {
                if !notchStyle {
                    pillsRow
                        .padding(12)
                        .background(dragStrip)
                }
            } else {
                transcriptZone
            }
            ComposerView(
                model: composerModel,
                providerStore: providerStore,
                shortcutStore: shortcutStore,
                isStreaming: store.isStreaming,
                focusBump: state.focusBump,
                editorMode: $draftEditorShown,
                onSend: { text, attachments in store.send(text, attachments: attachments) },
                onStop: { store.stop() },
                onFocusRequest: { state.focusBump += 1 },
                onClose: onClose
            )
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(key: ComposerHeightKey.self, value: geometry.size.height)
                }
            )
            .onPreferenceChange(ComposerHeightKey.self) { height in
                fitBox.composer = height
                reportFit()
            }
        }
        .background(
            GeometryReader { geometry in
                Color.clear.preference(key: ContentHeightKey.self, value: geometry.size.height)
            }
        )
        .onPreferenceChange(ContentHeightKey.self) { height in
            if store.messages.isEmpty, !draftEditorShown {
                onCompactHeightChange(height)
            }
        }
    }

    // MARK: - Header pills

    // Model pill caps at 46% of the row and truncates the id; the action
    // cluster is fixedSize — it never compresses (4a).
    private var pillsRow: some View {
        HStack(spacing: 10) {
            leadingPill(compact: false)
            Spacer(minLength: 0)
            actionPill(compact: false)
                .fixedSize()
        }
        .background(
            GeometryReader { geometry in
                Color.clear.preference(key: HeaderWidthKey.self, value: geometry.size.width)
            }
        )
        .onPreferenceChange(HeaderWidthKey.self) { headerWidth = $0 }
    }

    /// The header's left pill: the model switcher in chat mode, the project
    /// switcher in terminal mode.
    @ViewBuilder
    private func leadingPill(compact: Bool) -> some View {
        switch state.mode {
        case .chat: modelPill(compact: compact)
        case .terminal: projectPill(compact: compact)
        case .agents: agentPeriodPill(compact: compact)
        }
    }

    /// Agents mode's left pill: the period the cards cover.
    private func agentPeriodPill(compact: Bool) -> some View {
        Menu {
            ForEach(AgentPeriod.allCases) { period in
                Button {
                    state.agentPeriod = period
                } label: {
                    if period == state.agentPeriod {
                        Label(period.label, systemImage: "checkmark")
                    } else {
                        Text(period.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .font(.system(size: 10, weight: .medium))
                Text(state.agentPeriod.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(compact && projectPillHovered ? .primary : .secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, compact ? 4 : 6)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Period\(AppShortcut.selector.hint) — ⌘[ / ⌘] step through")
        .modifier(OptionalPillBackground(enabled: !compact, hovered: projectPillHovered, pressed: false))
        .onHover { projectPillHovered = $0 }
    }

    /// Terminal projects: separate groups of tabs. Each is named after its
    /// first tab's folder until renamed; ⌘B cycles them.
    private func projectPill(compact: Bool) -> some View {
        Button {
            projectsShown.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .medium))
                Text(terminals.activeProject?.name ?? "New project")
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .layoutPriority(1)
            }
            .foregroundStyle(compact && (projectPillHovered || projectsShown) ? .primary : .secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, compact ? 4 : 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Switch terminal project\(AppShortcut.selector.hint)\(AppShortcut.nextProject.display.isEmpty ? "" : " — \(AppShortcut.nextProject.display) cycles")")
        .fixedSize()
        .modifier(OptionalPillBackground(enabled: !compact, hovered: projectPillHovered, pressed: projectsShown))
        .onHover { projectPillHovered = $0 }
        .popover(isPresented: $projectsShown, arrowEdge: .bottom) {
            TerminalProjectSwitcher(store: terminals) {
                projectsShown = false
                state.focusBump += 1
            }
        }
    }

    // Delta 5 (7c): a cascading provider→model→effort popover, not a Menu.
    // Effort appears only for models with explicit capability metadata; browsing
    // any lane must not switch what the next message uses until a row commits.
    /// `compact`: the notch band's pill — model name only, slimmer, capped by
    /// the band rather than the header row.
    private func modelPill(compact: Bool) -> some View {
        Button {
            switcherShown.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(compact ? switcherShortLabel : switcherLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .layoutPriority(1)
            }
            .foregroundStyle(compact && (modelPillHovered || switcherShown) ? .primary : .secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, compact ? 4 : 6)
            // Whole pill is clickable — plain-style controls only hit-test
            // opaque pixels without an explicit content shape.
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(compact
              ? "\(switcherLabel) — click to switch; applies to your next message\(AppShortcut.selector.hint)"
              : "Switch provider & model — applies to your next message\(AppShortcut.selector.hint)")
        .fixedSize(horizontal: false, vertical: true)
        // The notch band's pills have no capsule backing: hover and the open
        // switcher read through the label brightening instead.
        .modifier(OptionalPillBackground(
            enabled: !compact, hovered: modelPillHovered, pressed: switcherShown
        ))
        .onHover { modelPillHovered = $0 }
        .popover(isPresented: $switcherShown, arrowEdge: .bottom) {
            ProviderSwitcher(store: providerStore)
        }
        // Invisible cap: the visible pill hugs its content, but never exceeds
        // 46% of the header row (the label truncates instead). The notch band
        // caps the compact pill itself.
        .frame(maxWidth: compact ? .infinity : max(headerWidth * 0.46, 140), alignment: .leading)
    }

    // Icon grid (4b): 14pt symbols in fixed 20×20 slots, 8pt gap, 4×8 padding
    // ≙ 28pt capsule height; active states are plain circular fills over the
    // slot — no negative margins.
    private func actionPill(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if state.mode == .chat {
            Button {
                historyShown.toggle()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14))
                    .frame(width: 20, height: 20)
                    .background(historyShown ? Color.primary.opacity(0.14) : .clear, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(for: .history)
            .help("Recent chats\(AppShortcut.history.hint)")
            .popover(isPresented: $historyShown, arrowEdge: .bottom) {
                HistoryPopover(store: store)
            }
            }
            if state.mode != .agents {
            Button {
                if state.mode == .terminal {
                    // ⌘N: a new project (⌘T is the new tab).
                    terminals.newProject()
                    state.focusBump += 1
                } else {
                    store.newChat()
                }
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 14))
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(for: .newChat)
            .help((state.mode == .terminal ? "New project" : "New chat") + AppShortcut.newChat.hint)
            }
            if agentsEnabled || state.mode == .agents {
                Button {
                    state.toggleAgents()
                    state.focusBump += 1
                } label: {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.system(size: 14))
                        .accentWhenActive(state.mode == .agents, accent)
                        .frame(width: 20, height: 20)
                        .background(state.mode == .agents ? Color.primary.opacity(0.14) : .clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help((state.mode == .agents
                       ? (state.modeAfterAgents == .terminal ? "Back to terminal" : "Back to chat")
                       : "Coding agents") + AppShortcut.toggleAgents.hint)
            }
            if terminalEnabled || state.mode == .terminal {
                Button {
                    state.mode = state.mode == .terminal ? .chat : .terminal
                    state.focusBump += 1
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 14))
                        .accentWhenActive(state.mode == .terminal, accent)
                        .frame(width: 20, height: 20)
                        .background(state.mode == .terminal ? Color.primary.opacity(0.14) : .clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help((state.mode == .terminal ? "Back to chat" : "Terminal") + AppShortcut.toggleTerminal.hint)
            }
        }
        // The pin button is out of the header for now; its shortcut (⌘P by
        // default, Settings › Shortcuts) still pins and unpins.
        .keyCommand(for: .pin) { state.pinned.toggle() }
        .foregroundStyle(compact && actionPillHovered ? .primary : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, compact ? 2 : 4)
        .modifier(OptionalPillBackground(enabled: !compact, hovered: actionPillHovered, pressed: false))
        .onHover { actionPillHovered = $0 }
    }

    /// The notch band's model pill: the model alone. The provider and effort
    /// are in its tooltip and at the top of the switcher.
    private var switcherShortLabel: String {
        guard let provider = providerStore.selectedProvider,
              providerStore.hasSetupEvidence(provider) else { return "Set up a provider…" }
        let model = providerStore.currentModel
        return model.isEmpty ? "no model" : model
    }

    /// Notch style's header: the model pill left of the notch, the action pill
    /// right of it, in the band level with the camera. The panel is centered
    /// on the notch, so each side gets half of what the notch leaves.
    private var notchBand: some View {
        GeometryReader { geometry in
            let side = max(0, (geometry.size.width - state.notchWidth) / 2 - NotchOutline.shoulder)
            HStack(spacing: 0) {
                // Each side: its pill on the outside, the running-agent
                // badge hugging the notch (glyphs left, reading right) —
                // where the closed island's wings sit.
                HStack(spacing: 0) {
                    leadingPill(compact: true)
                        .padding(.leading, 12)
                        .padding(.trailing, 8)
                    Spacer(minLength: 0)
                    NotchAgentGlyphs()
                }
                .frame(width: side, alignment: .leading)
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    NotchAgentReading()
                    Spacer(minLength: 0)
                    actionPill(compact: true)
                        .fixedSize()
                        .padding(.trailing, 12)
                        .padding(.leading, 8)
                }
                .frame(width: side, alignment: .trailing)
            }
            .padding(.horizontal, NotchOutline.shoulder)
            .frame(width: geometry.size.width, height: state.notchInset)
        }
        .frame(height: state.notchInset)
    }

    private var switcherLabel: String {
        // A fresh install has a selection (selectedID is non-optional) but no
        // configured provider — naming one here reads as "ready to chat" and the
        // user only learns otherwise from an error after typing. Say what the
        // next step actually is; the click lands in the switcher, whose footer
        // opens Settings › Providers. hasSetupEvidence, NOT isConfigured: a
        // transient failed Codex check must not rename a set-up provider mid-
        // conversation. (Cheap per render: secrets and tokens are memory-cached,
        // the rest are dictionary lookups.)
        guard let provider = providerStore.selectedProvider,
              providerStore.hasSetupEvidence(provider) else { return "Set up a provider…" }
        let model = providerStore.currentModel
        let effort = providerStore.currentReasoningEffort.map { " · \($0)" } ?? ""
        return "\(provider.name) · \(model.isEmpty ? "no model" : model)\(effort)"
    }

    // MARK: - Transcript

    private var transcriptZone: some View {
        let streamingID = store.isStreaming ? store.messages.last(where: { $0.role == .assistant })?.id : nil
        let revealingID: UUID? = store.reveal?.messageID
        let revealFade: TextReveal? = store.reveal?.fade
        let bubbleMaxWidth = max(220, (transcriptWidth - 32) * 0.78)
        let hits = findShown ? findHits : []
        let activeHit = hits.indices.contains(findIndex) ? hits[findIndex] : nil
        let matchedIDs = Set(hits.map(\.messageID))
        let query = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // Retry / Edit prompt ride the last row that can host them (same
        // one-row gating trick as `find`): they re-run the last turn, so the end
        // of the transcript is both where they apply and where the eye already
        // is. Trailing activity rows are skipped — a turn whose reply came back
        // EMPTY has its row removed by the streamTask tail, which can leave a
        // gray "searched the web" line last, and that is precisely the moment
        // the user needs Retry.
        let rerunID: UUID? = store.canRerunLastTurn
            ? store.messages.last(where: { $0.role != .activity })?.id
            : nil
        return ScrollViewReader { proxy in
            trackingBottomPin(
                ScrollView {
                    // Plain VStack, deliberately: LazyVStack re-estimates row heights as
                    // items load during scrolling, and with variable-height text rows the
                    // fluctuating content height fights NSScrollView's position
                    // adjustments — an infinite re-layout loop that froze the app.
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(store.messages) { message in
                            // Hoisted out of the initializer: inline ternaries here
                            // tipped the type-checker over its time limit.
                            let id: UUID = message.id
                            let revealing: Bool = id == revealingID
                            // Nil for messages with no hit, so every other row
                            // stays Equatable-gated while typing.
                            let rowFind: MessageFind? = matchedIDs.contains(id)
                                ? MessageFind(
                                    query: query,
                                    activeOccurrence: activeHit?.messageID == id ? activeHit?.occurrence : nil
                                )
                                : nil
                            // Nil for every row but the still-empty streaming one
                            // (same gating trick as `find`), so status updates
                            // repaint exactly one row.
                            let waiting: String? = id == streamingID && message.text.isEmpty
                                ? (store.pendingStatus ?? "Thinking…")
                                : nil
                            // Nil for every row but that same one, so the
                            // thinking arriving at wire rate repaints exactly
                            // one row (the `find` gating trick again).
                            let waitingReasoning: String? = waiting == nil
                                ? nil
                                : store.pendingReasoning
                            // Nil for every row but the one unattributed-failure
                            // error row (same gating trick again).
                            let capabilityAction: MessageRow.CapabilityAction? =
                                store.capabilityFailure?.errorMessageID == id
                                    ? store.capabilityFailure.map {
                                        MessageRow.CapabilityAction(
                                            model: $0.model, images: $0.sentImages, files: $0.sentFiles
                                        )
                                    }
                                    : nil
                            let flashing: Bool = id == copyFlashID
                            MessageRow(
                                message: message,
                                rerunnable: id == rerunID,
                                // The caret rides the fade head (Delta 4), so it
                                // outlives the NETWORK turn that streamingID
                                // tracks — the reveal can still be typing.
                                showCaret: id == streamingID || revealing,
                                bubbleMaxWidth: bubbleMaxWidth,
                                find: rowFind,
                                reveal: revealing ? revealFade : nil,
                                waitingStatus: waiting,
                                waitingReasoning: waitingReasoning,
                                capabilityAction: capabilityAction,
                                copyFlash: flashing,
                                onFork: { store.fork(at: id) },
                                onRetry: { store.retryLastTurn() },
                                onEditPrompt: editLastPrompt,
                                fullText: { store.fullText(of: id) },
                                onRecordException: { store.recordManualCapabilityException($0) }
                            )
                            .equatable()
                            .transition(rowTransition(for: message.role))
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    // Rows only: outside the ScrollView it would animate scrolls
                    // too (see scrollToBottom).
                    .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.18), value: store.messages.count)
                    // Room for the pills the transcript scrolls under. Notch
                    // style has them in the band above.
                    .padding(.top, notchStyle ? 12 : 56)
                    .padding(.horizontal, 16)
                    // No extra bottom inset: the composer has its own top
                    // padding, and the last row already ends in the footer's
                    // slot and the scroll anchor's row gap.
                    .padding(.bottom, 0)
                    // The rows' full natural height, paddings included, for
                    // the notch style to size the panel to its content.
                    .background(
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: TranscriptContentHeightKey.self, value: geometry.size.height
                            )
                        }
                    )
                    .onPreferenceChange(TranscriptContentHeightKey.self) { height in
                        fitBox.transcript = height
                        reportFit()
                    }
                    .background(BottomFollower { pinnedToBottom && awaitingReply })
                    // 5d: the restore reveal. Opacity/offset on the group only —
                    // it cannot change any row's metrics, so nothing re-measures.
                    .opacity(transcriptRevealed ? 1 : 0)
                    .offset(y: transcriptRevealed || reduceMotion ? 0 : 8)
                }
            )
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(key: TranscriptWidthKey.self, value: geometry.size.width)
                }
            )
            .onPreferenceChange(TranscriptWidthKey.self) { transcriptWidth = $0 }
            .mask(topFade)
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    if !notchStyle {
                        pillsRow
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                            // The bar tucks up under the pills (5a): the row's bottom
                            // inset drops to 4 while it's open.
                            .padding(.bottom, findShown ? 4 : 12)
                            .background(dragStrip)
                    }
                    if findShown {
                        findBar(matchCount: hits.count)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)
                            .padding(.bottom, 2)
                            .transition(.opacity)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: findShown)
            // Recompute from state rather than closing over `currentMatch`: the
            // captured value belongs to the body evaluation that installed the
            // closure, which is not guaranteed to be the post-change one.
            .onChange(of: findIndex) { _, index in
                let hits = findHits
                scrollToMatch(hits.indices.contains(index) ? hits[index] : nil, proxy)
            }
            .onChange(of: findQuery) { _, _ in
                findIndex = 0
                scrollToMatch(findHits.first, proxy)
            }
            .overlay(alignment: .bottom) {
                if showNewMessagesPill {
                    newMessagesPill(proxy)
                        .padding(.bottom, 4)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: showNewMessagesPill)
            .onChange(of: store.messages.last?.text) { _, _ in
                if pinnedToBottom {
                    scrollToBottom(proxy)
                } else {
                    showNewMessagesPill = true
                }
            }
            .onChange(of: store.messages.count) { _, _ in
                if pinnedToBottom {
                    scrollToBottom(proxy)
                } else {
                    showNewMessagesPill = true
                }
            }
            // Resized text changes every row's height: someone reading the end
            // stays at the end.
            .onChange(of: chatFontSize) { _, _ in
                guard pinnedToBottom else { return }
                DispatchQueue.main.async { scrollToBottom(proxy) }
            }
            .onChange(of: pinnedToBottom) { _, pinned in
                if pinned { showNewMessagesPill = false }
            }
            // A message you just sent always scrolls into view, even if you had
            // scrolled up (only incoming replies respect your position). Re-pin
            // so the reply that follows keeps following. The scroll waits for
            // the new row's layout, then repeats once for rows that settle late.
            .onChange(of: store.sendTick) { _, _ in
                pinnedToBottom = true
                showNewMessagesPill = false
                DispatchQueue.main.async { scrollToBottom(proxy) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    scrollToBottom(proxy)
                }
            }
            // Pre-scroll a restored transcript to the bottom while it is still
            // invisible, so the reveal shows the end of the conversation with no
            // visible scroll jump (5d). onAppear covers the empty→loaded case
            // (this subtree is new); onChange covers replacing an open chat.
            .onAppear { scrollToBottom(proxy) }
            .onChange(of: store.restoreTick) { _, _ in
                scrollToBottom(proxy)
            }
        }
    }

    /// Pull the last question back into the composer to reword and send again.
    /// The transcript loses that turn immediately (Retry's twin), so the panel
    /// never shows a question the next send is about to replace.
    /// ⌘C with nothing selected: the latest reply's Copy button, feedback included.
    private func copyLatestResponse() {
        guard let reply = store.messages.last(where: { $0.role == .assistant && !$0.text.isEmpty }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(store.fullText(of: reply.id), forType: .string)
        copyFlashID = reply.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copyFlashID == reply.id { copyFlashID = nil }
        }
    }

    private func editLastPrompt() {
        guard let taken = store.takeLastUserMessageForEditing() else { return }
        composerModel.pendingAttachments = taken.attachments
        composerModel.injectedDraft = taken.text
    }

    // MARK: - Find in chat (⌘F)

    /// Every occurrence in the transcript, in reading order. Counted over
    /// DISPLAYED text (markdown syntax stripped, code/table content as rendered)
    /// so hit N is exactly the range the transcript paints as active.
    private var findHits: [FindHit] {
        let query = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var hits: [FindHit] = []
        for message in store.messages {
            let count = MarkdownRenderer.searchableStrings(for: message)
                .reduce(0) { $0 + FindHighlight.count(in: $1, query: query) }
            for occurrence in 0..<count {
                hits.append(FindHit(messageID: message.id, occurrence: occurrence))
            }
        }
        return hits
    }

    private func toggleFind() {
        if findShown {
            closeFind()
        } else {
            guard !store.messages.isEmpty else { return } // nothing to search
            findShown = true
            findIndex = 0
            findFocusBump += 1
        }
    }

    private func closeFind() {
        findShown = false
        findQuery = ""
        findIndex = 0
        state.focusBump += 1 // hand the caret back to the composer
    }

    private func stepMatch(_ delta: Int) {
        let count = findHits.count
        guard count > 0 else { return }
        findIndex = ((findIndex + delta) % count + count) % count // wraps both ways
    }

    /// Coarse fallback only. Rows that render real text views scroll themselves
    /// to the matched characters (`SelectableText.reveal`) — scrolling to the
    /// message here as well would fight that with a second, less precise jump.
    private func scrollToMatch(_ hit: FindHit?, _ proxy: ScrollViewProxy) {
        guard let hit,
              let message = store.messages.first(where: { $0.id == hit.messageID }),
              message.role == .activity || message.role == .error else { return }
        Self.withoutAnimation { proxy.scrollTo(hit.messageID, anchor: .center) }
    }

    private func findBar(matchCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            KeyRoutingTextField(
                text: $findQuery,
                placeholder: "Find in chat",
                focusBump: findFocusBump,
                onMoveUp: {
                    stepMatch(-1)
                    return true
                },
                onMoveDown: {
                    stepMatch(1)
                    return true
                },
                onReturn: { shift in
                    stepMatch(shift ? -1 : 1)
                    return true
                },
                onEscape: {
                    closeFind()
                    return true
                }
            )
            .frame(height: 16)
            Text(matchLabel(matchCount))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            findStepButton("chevron.up", item: .findPrevious, enabled: matchCount > 0) { stepMatch(-1) }
            findStepButton("chevron.down", item: .findNext, enabled: matchCount > 0) { stepMatch(1) }
            Button(action: closeFind) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            // Dimmer than the steppers (5a): stepping is the bar's job, ✕ isn't.
            .foregroundStyle(.secondary.opacity(0.78))
            .help("Close find (⎋)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .pillBackground()
    }

    private func matchLabel(_ count: Int) -> String {
        if findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        guard count > 0 else { return "No matches" }
        return "\(min(findIndex + 1, count)) of \(count)"
    }

    private func findStepButton(
        _ symbol: String,
        item: AppShortcut,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(!enabled)
        .keyboardShortcut(for: item)
        .help((symbol == "chevron.up" ? "Previous match" : "Next match") + item.hint)
    }

    /// ⌘[ / ⌘]: the chat's title in a dark band that grows out of the top
    /// edge — the black camera strip in the notch style, so it reads as the
    /// menu bar continuing down; the header in the floating style. It sits
    /// just below the header pills and never takes clicks.
    @ViewBuilder
    private var stepTitleBanner: some View {
        if let title = stepTitle, state.mode == .chat {
            let top = notchStyle ? state.notchInset : 52
            VStack(spacing: 0) {
                // The header stays uncovered: this overlay draws above the
                // pills, so the band starts beneath them. In the notch style
                // that strip is black already, so the two read as one.
                Color.clear.frame(height: top)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                    // Nothing else animating at that moment (the chat's own
                    // reveal, a resize) may carry the text's position along.
                    .animation(nil, value: title)
                    .background(
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(notchStyle ? 1 : 0.6), location: 0),
                                .init(color: .black.opacity(notchStyle ? 0.85 : 0.45), location: 0.55),
                                .init(color: .black.opacity(0), location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    /// Shows the banner, restarting the hold on every step so a quick run of
    /// ⌘[ presses keeps it up and only the last title fades.
    private func showStepTitle(_ title: String?) {
        stepTitleTask?.cancel()
        guard let title else {
            // A new chat has no title: fade out whatever is still showing.
            if stepTitle != nil {
                withAnimation(.easeIn(duration: 0.2)) { stepTitle = nil }
            }
            return
        }
        if stepTitle == nil {
            withAnimation(.easeOut(duration: 0.12)) { stepTitle = title }
        } else {
            // Already up: swap the text in place. Animating this change slid
            // the centred title between the old and new widths (the wiggle).
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap) { stepTitle = title }
        }
        stepTitleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: reduceMotion ? 0.2 : 0.5)) { stepTitle = nil }
        }
    }

    /// Transcript scrolls under the pills; the top 44pt fades out beneath them.
    private var topFade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: notchStyle && !findShown ? 16 : 44)
            Color.black
        }
    }

    private func rowTransition(for role: ChatRole) -> AnyTransition {
        guard !reduceMotion, role == .user else { return .opacity }
        return .opacity.combined(with: .move(edge: .bottom))
    }

    /// Disengage following on ANY upward scroll (offset decrease) — content
    /// growth also increases the bottom distance, and reacting to that would
    /// break following on every big streamed chunk; a shrinking transcript
    /// lowers the offset by itself, so that doesn't count either. Re-engage at
    /// the bottom, or within 40pt of it while moving DOWN: re-engaging there on
    /// the way up let the next streamed tick undo every scroll slower than 40pt
    /// per tick. State writes happen only on transitions.
    @ViewBuilder
    private func trackingBottomPin(_ content: some View) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: ScrollPin.self, of: { geometry in
                ScrollPin(
                    offset: geometry.contentOffset.y.rounded(),
                    contentHeight: geometry.contentSize.height.rounded(),
                    bottomDistance: (geometry.contentSize.height - geometry.containerSize.height - geometry.contentOffset.y).rounded()
                )
            }, action: { old, new in
                let movedUp = new.offset < old.offset && new.contentHeight >= old.contentHeight
                let movedDown = new.offset > old.offset
                if new.bottomDistance <= 2 || (movedDown && new.bottomDistance <= 40) {
                    if !pinnedToBottom { pinnedToBottom = true }
                } else if movedUp {
                    if pinnedToBottom { pinnedToBottom = false }
                }
            })
        } else {
            content // macOS 14: always follow (previous behavior)
        }
    }

    /// Every transcript scroll is a jump, never animated. An animated one runs
    /// on AppKit's NSScrollAnimationHelper, which was sampled in a locked-up
    /// app still running long after its scroll, rewriting the position every
    /// frame. All chats share this scroll view, so only a relaunch cleared it.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        Self.withoutAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
    }

    private static func withoutAnimation(_ body: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, body)
    }

    private func newMessagesPill(_ proxy: ScrollViewProxy) -> some View {
        let dark = scheme == .dark
        return Button {
            showNewMessagesPill = false
            scrollToBottom(proxy)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                Text("New messages")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(dark ? Theme.color("#f5f5f7") : Theme.color("#1d1d1f"))
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 13)
            .background(
                dark ? Theme.color("#2C2C30").opacity(0.95) : Theme.color("#FCFCFE").opacity(0.97),
                in: Capsule()
            )
            .overlay(Capsule().strokeBorder(
                dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                lineWidth: 0.5
            ))
            .shadow(
                color: dark ? .black.opacity(0.4) : Theme.color("#282850").opacity(0.18),
                radius: 12, y: 8
            )
        }
        .buttonStyle(.plain)
    }

    private struct ScrollPin: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var bottomDistance: CGFloat
    }
}

/// Keeps the enclosing scroll view at its end while `shouldFollow` says so.
///
/// For the wait before a reply, when nothing the transcript's own follows watch
/// is changing: the thinking window opens, and search/thinking entries are
/// inserted ABOVE the waiting row, pushing it under the fold. Those rows animate
/// in, and SwiftUI (preferences, onScrollGeometryChange) reports only the final
/// height, once, before the real document has grown to it, so a scroll made then
/// stops short and nothing corrects it. The AppKit views report every step.
private struct BottomFollower: NSViewRepresentable {
    let shouldFollow: () -> Bool

    func makeNSView(context: Context) -> FollowerView { FollowerView() }
    func updateNSView(_ view: FollowerView, context: Context) { view.shouldFollow = shouldFollow }

    final class FollowerView: NSView {
        var shouldFollow: () -> Bool = { false }
        private weak var scroll: NSScrollView?
        private var scheduled = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            scroll = window == nil ? nil : enclosingScrollView
            // Frames only, never the clip's bounds: a scroll must not trigger a
            // follow, or it would fight the user (and loop on its own scroll).
            for view in [scroll?.documentView, scroll?.contentView].compactMap({ $0 }) {
                view.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(sizeChanged),
                    name: NSView.frameDidChangeNotification, object: view
                )
            }
        }

        /// Deferred out of the layout pass that posted it, once per pass.
        @objc private func sizeChanged() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.follow()
            }
        }

        private func follow() {
            guard let scroll, let document = scroll.documentView, shouldFollow() else { return }
            let clip = scroll.contentView
            let end = document.frame.height - clip.bounds.height
            guard end > 0, clip.bounds.minY < end - 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: end))
            scroll.reflectScrolledClipView(clip)
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TranscriptContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ComposerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The notch style's measured content heights (see `ChatView.fitBox`).
final class FitBox {
    var transcript: CGFloat = 0
    var composer: CGFloat = 0
}

private struct TranscriptWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 680
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct HeaderWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 680
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Equatable so unchanged rows skip body re-evaluation entirely during
/// streaming ticks and keystrokes — no markdown segmentation, no
/// attributed-string rebuilds, no measurement.
private struct MessageRow: View, Equatable {
    let message: ChatMessage
    /// True for the LAST row only, and only while the last turn can be re-run:
    /// it carries Retry / Edit prompt. Part of == like `find`, so the rest of
    /// the transcript stays gated when a turn ends.
    var rerunnable = false
    let showCaret: Bool
    let bubbleMaxWidth: CGFloat
    /// Nil unless this message contains a ⌘F hit. Part of ==, so a row repaints
    /// when its own highlights change and stays gated otherwise.
    var find: MessageFind?
    /// Delta 4 streaming fade. Also part of ==: the fade advances on ticks where
    /// `message.text` does NOT change (running out after the last commit), and
    /// without this the row would stay gated and the head would never settle.
    var reveal: TextReveal?
    /// Non-nil only for the streaming row while it has NO text yet: the label the
    /// waiting indicator pulses ("Thinking…", or the provider's latest `.status`).
    /// Part of == so a status change repaints exactly this row.
    var waitingStatus: String?
    /// Non-nil only for that same row once thinking has arrived: the text the
    /// waiting indicator scrolls. Part of == so it repaints only this row.
    var waitingReasoning: String?
    /// Non-nil only for the error row of an unattributed send failure that
    /// carried image/file parts: the "don't send X to this model again" manual
    /// exception, offered where the problem appeared. Part of ==.
    struct CapabilityAction: Equatable {
        var model: String
        var images: Bool
        var files: Bool
    }
    var capabilityAction: CapabilityAction?
    /// ⌘C copied this reply: its Copy button shows "Copied", as if clicked.
    var copyFlash = false
    /// Ignored by ==: it captures only stable references (store + message id).
    /// Right-click menu only (no button).
    var onFork: () -> Void = {}
    /// Likewise ignored by ==.
    var onRetry: () -> Void = {}
    var onEditPrompt: () -> Void = {}
    /// Likewise ignored by ==. Resolves at click time to the text that has
    /// ARRIVED, which differs from `message.text` while the typewriter is still
    /// revealing this row — Copy promises the whole response.
    var fullText: () -> String = { "" }
    /// Likewise ignored by ==.
    var onRecordException: (ContentCapability) -> Void = { _ in }

    @Environment(\.chatScale) private var chatScale
    @AppStorage("bubbleStyle") private var bubbleStyleRaw = BubbleStyle.accentTint.rawValue
    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    @Environment(\.colorScheme) private var scheme
    @State private var copied = false

    /// Single-text-view rows (user bubble, activity, error) render one string,
    /// so the message's occurrence numbering IS the view's.
    private var textFind: TextFind? {
        find.map { TextFind(query: $0.query, active: $0.activeOccurrence) }
    }

    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.rerunnable == rhs.rerunnable
            && lhs.copyFlash == rhs.copyFlash
            && lhs.showCaret == rhs.showCaret
            && lhs.find == rhs.find
            && lhs.reveal == rhs.reveal
            && lhs.waitingStatus == rhs.waitingStatus
            && lhs.waitingReasoning == rhs.waitingReasoning
            && lhs.capabilityAction == rhs.capabilityAction
            && abs(lhs.bubbleMaxWidth - rhs.bubbleMaxWidth) < 0.5
    }

    var body: some View {
        switch message.role {
        case .user:
            let style = BubbleStyle(rawValue: bubbleStyleRaw) ?? .accentTint
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) {
                        if !message.attachments.isEmpty {
                            ForEach(message.attachments) { attachment in
                                Label(attachment.filename, systemImage: "paperclip")
                                    .font(.system(size: 11 * chatScale))
                                    .foregroundStyle(style == .accentFill
                                        ? Theme.contrastingForeground(on: accentHex).opacity(0.75)
                                        : Color.secondary)
                            }
                        }
                        if !message.text.isEmpty {
                            SelectableText(
                                attributed: MarkdownRenderer.plain(
                                    message.text,
                                    color: Theme.bubbleForegroundNSColor(style: style, accentHex: accentHex),
                                    scale: chatScale
                                ),
                                find: textFind
                            )
                        }
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 14)
                    .background(
                        Theme.bubbleFill(style: style, accentHex: accentHex, dark: scheme == .dark),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .frame(maxWidth: bubbleMaxWidth, alignment: .trailing)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                // Only when this bubble is the last thing in the transcript, i.e.
                // the reply came back empty and left nothing else to hang them on.
                if rerunnable { rerunRow() }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            // Before the first token the row has nothing but a caret to show, and
            // a Codex cold start plus silent reasoning can hold that state for
            // tens of seconds — which reads as a frozen app. Pulse a status
            // instead until real text arrives.
            if let waitingStatus, message.text.isEmpty {
                WaitingIndicator(status: waitingStatus, reasoning: waitingReasoning)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    // Only reachable once the answer has text, because the empty
                    // streaming row takes the branch above — so a reasoning
                    // stream never re-measures a text view while it arrives, and
                    // collapsed (the default) this renders no text view at all.
                    if let reasoning = message.reasoning, !reasoning.isEmpty {
                        ReasoningDisclosure(text: reasoning)
                    }
                    AssistantMessageView(
                        text: message.text, showCaret: showCaret, find: find, reveal: reveal
                    )
                    // Always visible once the response is complete; occupies its
                    // space during streaming (opacity only) so finishing never
                    // reflows the transcript.
                    if !message.text.isEmpty {
                        HStack(spacing: 12) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fullText(), forType: .string)
                                copied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                            } label: {
                                let shown = copied || copyFlash
                                Label(shown ? "Copied" : "Copy", systemImage: shown ? "checkmark" : "doc.on.doc")
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                            }
                            .help("Copy the whole response" + (rerunnable ? AppShortcut.copyResponse.hint : ""))
                            if rerunnable {
                                rerunButtons
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11 * chatScale))
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                        .opacity(showCaret ? 0 : 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu {
                    Button("Copy Message") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(fullText(), forType: .string)
                    }
                    Button("Fork Here", action: onFork)
                    if rerunnable {
                        Divider()
                        Button("Retry", action: onRetry)
                        Button("Edit Prompt…", action: onEditPrompt)
                    }
                }
            }
        case .activity:
            Label { Text(FindHighlight.paint(message.text, find: textFind)) } icon: {
                Image(systemName: "sparkles")
            }
                .font(.system(size: 11 * chatScale))
                .foregroundStyle(.primary.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .error:
            VStack(alignment: .leading, spacing: 6) {
                Label { Text(FindHighlight.paint(message.text, find: textFind)) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                    .font(.system(size: 12 * chatScale)) // .callout at the default size
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                if let action = capabilityAction {
                    HStack(spacing: 12) {
                        if action.images {
                            Button {
                                onRecordException(.images)
                            } label: {
                                Text("Don't send images to \(action.model) again")
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                            }
                        }
                        if action.files {
                            Button {
                                onRecordException(.files)
                            } label: {
                                Text("Don't send PDFs directly to \(action.model) again")
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11 * chatScale))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 22)
                }
                // A failed send is the moment retry matters most — the fix
                // (add a key, switch model) happens elsewhere and the user
                // comes back needing exactly this.
                if rerunnable { rerunRow(leadingPadding: 22) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The rerun actions as their own row, for the branches that have no action
    /// cluster to join (the assistant row folds `rerunButtons` into its existing
    /// Copy HStack instead, which is where this styling comes from).
    private func rerunRow(leadingPadding: CGFloat = 0) -> some View {
        HStack(spacing: 12) { rerunButtons }
            .buttonStyle(.plain)
            .font(.system(size: 11 * chatScale))
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
            .padding(.leading, leadingPadding)
    }

    /// Re-run the last turn: same question to whatever the pill now names, or
    /// the question back in the composer to reword.
    @ViewBuilder
    private var rerunButtons: some View {
        Button(action: onRetry) {
            Label("Retry", systemImage: "arrow.clockwise")
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .help("Ask again — switch the model in the pill first to retry with a different one" + AppShortcut.retry.hint)
        Button(action: onEditPrompt) {
            Label("Edit prompt", systemImage: "pencil")
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .help("Put your last message back in the composer to edit and resend" + AppShortcut.editPrompt.hint)
    }
}

/// The model's thinking, collapsed by default: a chat panel is for the answer,
/// and reasoning summaries routinely run longer than the reply they precede.
///
/// Expansion is local state, so opening one row never touches another; and the
/// row only reaches this view once the answer has text (an empty streaming row
/// renders the waiting indicator instead), so nothing here re-measures while
/// reasoning is still arriving.
private struct ReasoningDisclosure: View {
    let text: String

    @Environment(\.chatScale) private var chatScale
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8 * chatScale, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Image(systemName: "brain")
                        .font(.system(size: 10 * chatScale))
                    Text("Reasoning")
                        .font(.system(size: 11 * chatScale, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide the model's thinking" : "Show the model's thinking")
            if expanded {
                SelectableText(attributed: MarkdownRenderer.attributedReasoning(text, scale: chatScale))
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Theme.liftedBorder(dark: scheme == .dark))
                            .frame(width: 1)
                    }
                    // The rule ends where the thinking does; without this the
                    // last line butts straight into the answer below it.
                    .padding(.bottom, 6)
            }
        }
    }
}

/// What an empty streaming row shows while the network turn has produced no text
/// yet: a pulsing status plus, once the wait is long enough to read as a hang,
/// an elapsed counter. The pulse is a repeatForever opacity animation — CA-driven
/// per the caret rule, so no tick ever re-evaluates SwiftUI. Replaced by the
/// normal caret/text rendering the moment the first characters commit.
struct WaitingIndicator: View {
    let status: String
    /// The model's thinking so far. When it is present the row shows a scrolling
    /// window onto it instead of the bare status — a reasoning model can spend a
    /// minute here, and one truncated line wastes the most interesting thing on
    /// screen.
    var reasoning: String?

    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    @Environment(\.chatScale) private var chatScale
    @State private var pulsing = false
    @State private var startedAt = Date()
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Visible lines of thinking, collapsed and expanded. Both are FIXED — the
    /// text scrolls inside the window rather than growing it, which is what
    /// keeps a token arriving from reflowing the transcript. (The old
    /// single-line status relied on `lineLimit(1)` for the same reason; a fixed
    /// window gets it structurally, and shows two more lines.)
    static let collapsedLines = 3
    static let expandedLines = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Theme.color(accentHex))
                    .frame(width: 7, height: 7)
                    .animation(Self.pulse) { $0.opacity(pulsing ? 0.25 : 1) }
                Text(thinking ? "Thinking" : status)
                    .font(.system(size: 13 * chatScale))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .animation(Self.pulse) { $0.opacity(pulsing ? 0.55 : 1) }
                ElapsedLabel(since: startedAt)
                    .fixedSize()
                if thinking {
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            expanded.toggle()
                        }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9 * chatScale, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? "Show less thinking" : "Show more thinking")
                }
            }
            if let reasoning, thinking {
                ThinkingScroller(
                    text: reasoning,
                    lines: expanded ? Self.expandedLines : Self.collapsedLines,
                    scale: chatScale
                )
                // Same top fade the transcript uses under the pills: a window
                // onto scrolling text otherwise cuts the line above in half.
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.22),
                            .init(color: .black, location: 1),
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                )
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { pulsing = true }
    }

    /// Scoped to the opacities above, never `withAnimation`: a repeating
    /// transaction also animates any layout change that lands in it, and a
    /// transcript height caught that way oscillates forever. The scroll view is
    /// shared by every chat, so scrolling stays broken until relaunch.
    private static let pulse = Animation.easeInOut(duration: 0.8).repeatForever(autoreverses: true)

    private var thinking: Bool {
        !(reasoning ?? "").isEmpty
    }
}

/// A fixed-height window onto text that is still arriving, which follows the
/// end as it grows.
///
/// AppKit-backed for the same reason the composer is: this updates at wire rate
/// (50–150 chunks/s from a reasoning model), and a SwiftUI `Text` would re-measure
/// the whole accumulated string every time. Here the height is a constant the
/// caller picks, so SwiftUI never measures the content at all — and the text
/// view is APPENDED to rather than rebuilt, since each update carries the same
/// string plus a suffix.
struct ThinkingScroller: NSViewRepresentable {
    let text: String
    var lines: Int
    var scale: CGFloat = 1

    static func font(scale: CGFloat) -> NSFont { NSFont.systemFont(ofSize: 11.5 * scale) }
    /// The exact height `lines` of this font occupy — the harness pins the view
    /// to it, since a window that grows with its content is the whole bug.
    static func height(lines: Int, scale: CGFloat = 1) -> CGFloat {
        ceil(NSLayoutManager().defaultLineHeight(for: font(scale: scale))) * CGFloat(lines) + 4
    }

    final class Coordinator {
        var shown = ""
        var scale: CGFloat = 1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("Model thinking")

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // Drops fall through to the panel-wide attachment target.
        textView.unregisterDraggedTypes()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let shown = context.coordinator.shown
        let rescaled = context.coordinator.scale != scale
        guard text != shown || rescaled else { return }

        // Whether to follow is decided BEFORE the append: a user who scrolled up
        // to read is reading, and yanking them back is the transcript's own rule.
        let following = context.coordinator.shown.isEmpty || isAtBottom(scroll)
        if text.hasPrefix(shown), !rescaled {
            textView.textStorage?.append(rendered(String(text.dropFirst(shown.count))))
        } else {
            textView.textStorage?.setAttributedString(rendered(text))
        }
        context.coordinator.shown = text
        context.coordinator.scale = scale
        // Unanimated, per the follow-scroll rule: at this update rate an
        // animation would restart every tick and layout would never settle.
        if following { textView.scrollToEndOfDocument(nil) }
    }

    private func isAtBottom(_ scroll: NSScrollView) -> Bool {
        let visible = scroll.contentView.bounds
        let total = scroll.documentView?.frame.height ?? 0
        return total <= visible.height || visible.maxY >= total - 8
    }

    /// Emphasis markers are dropped as the text arrives — reasoning summaries
    /// arrive with `**bold**` section headings, and a live feed showing the
    /// asterisks looks broken.
    ///
    /// Stripped per APPENDED CHUNK, not over the whole trace: this runs at wire
    /// rate, so anything O(accumulated text) here is O(n²) over a turn. That
    /// rules out a real markdown pass (the settled copy gets one — see
    /// `MarkdownRenderer.attributedReasoning`, which the disclosure uses once
    /// the answer arrives) and it is why `_` is left alone: character-wise
    /// stripping cannot tell emphasis from an identifier, and `snake_case` in a
    /// thought is likelier than underscore emphasis.
    static func stripEmphasis(_ chunk: String) -> String {
        String(chunk.filter { $0 != "*" && $0 != "`" && $0 != "#" })
    }

    private func rendered(_ string: String) -> NSAttributedString {
        NSAttributedString(string: Self.stripEmphasis(string), attributes: [
            .font: Self.font(scale: scale),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: Self.height(lines: lines, scale: scale))
    }
}

/// "24s" beside the waiting status — appears only after 8 s, when slow starts
/// needing reassurance separate from ordinary latency. A 1 Hz TimelineView on
/// its own leaf view: seeded from a stable @State date, never `.now` (which
/// would re-create the schedule on every evaluation — the trap the caret rule
/// exists for), so a tick re-evaluates nothing but this label.
private struct ElapsedLabel: View {
    let since: Date
    @Environment(\.chatScale) private var chatScale

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(since))
            if seconds >= 8 {
                Text("\(seconds)s")
                    .font(.system(size: 11 * chatScale).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Sizes itself to exactly what it is offered and offers exactly that to its
/// content, so a child that can't compress overflows (and is clipped by the
/// caller) instead of making this view larger than its window.
struct ExactProposalLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Only an unspecified dimension needs the content's own answer.
        guard proposal.width == nil || proposal.height == nil else {
            return CGSize(width: proposal.width!, height: proposal.height!)
        }
        let ideal = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}


/// ChatView's reactions to the panel's chat key commands: ⌘C / ⌘E on the
/// latest reply, and the ⌘[ / ⌘] title banner.
private struct ChatKeyActions: ViewModifier {
    @ObservedObject var state: PanelState
    @ObservedObject var store: ChatStore
    let onCopy: () -> Void
    let onEditPrompt: () -> Void
    let onStepTitle: (String?) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: state.copyResponseRequest) { _, _ in onCopy() }
            .onChange(of: state.editPromptRequest) { _, _ in onEditPrompt() }
            .onChange(of: store.stepAnnouncement) { _, announcement in
                guard let announcement else { return }
                onStepTitle(announcement.title)
            }
    }
}

private extension View {
    /// A header toggle's icon in the accent colour while its mode is on, like
    /// the composer's web search globe. Otherwise it keeps inheriting the
    /// bar's style (dimmed, brighter on hover).
    @ViewBuilder func accentWhenActive(_ active: Bool, _ accent: Color) -> some View {
        if active { foregroundStyle(accent) } else { self }
    }
}

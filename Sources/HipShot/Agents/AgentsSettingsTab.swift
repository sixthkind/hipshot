import SwiftUI

/// Settings › Monitor: the coding-agent monitor and its notch indicator.
struct AgentsSettingsTab: View {
    @AppStorage(AgentMonitor.enabledKey) private var enabled = true
    @AppStorage(AgentIndicator.enabledKey) private var indicator = true
    @AppStorage(AgentIndicatorReading.key) private var reading = AgentIndicatorReading.elapsed.rawValue
    @AppStorage(AgentKind.claude.enabledKey) private var claude = true
    @AppStorage(AgentKind.codex.enabledKey) private var codex = true
    @AppStorage(AgentKind.opencode.enabledKey) private var opencode = true

    var body: some View {
        Form {
            Section {
                Toggle("Monitor coding agents", isOn: $enabled)
            } footer: {
                Text("Reads the local logs of Claude Code, Codex and OpenCode to show their usage, spend and plan limits in the Agents view (\(AppShortcut.toggleAgents.display.isEmpty ? "the gauge button" : AppShortcut.toggleAgents.display)). Nothing is sent anywhere. Claude's plan limits are read by asking your installed Claude Code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show beside the notch while an agent works", isOn: $indicator)
                Picker("Indicator shows", selection: $reading) {
                    ForEach(AgentIndicatorReading.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .disabled(!indicator)
            } header: {
                Text("Notch indicator")
            } footer: {
                Text("A glyph in each agent's colour appears left of the notch, with a reading on the right. It stays while the panel is closed, and moves into the panel's top band when the notch panel is open. Click it to open the Agents view. Needs a MacBook notch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!enabled)
            Section {
                harnessToggle(.claude, $claude)
                harnessToggle(.codex, $codex)
                harnessToggle(.opencode, $opencode)
            } header: {
                Text("Harnesses")
            }
            .disabled(!enabled)
            Section {
                ForEach(Array(AgentMonitor.watchedLocations().enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 6) {
                        Image(systemName: item.0.symbol).foregroundStyle(item.0.color).frame(width: 16)
                        Text(abbreviate(item.1))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(FileManager.default.fileExists(atPath: item.1) ? .primary : .tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            } header: {
                Text("Read from")
            } footer: {
                Text("Greyed-out locations don't exist on this Mac yet. Costs are API list prices for the tokens used; a subscription does not bill them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func harnessToggle(_ kind: AgentKind, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) {
            HStack(spacing: 6) {
                Image(systemName: kind.symbol).foregroundStyle(kind.color).frame(width: 16)
                Text(kind.displayName)
            }
        }
    }

    private func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

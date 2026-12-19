import SwiftUI

/// The terminal's tab strip: one tab per session sharing the width equally, an
/// x on each to close it, and a + at the right end for a new terminal.
struct TerminalTabBar: View {
    @ObservedObject var store: TerminalSessionStore
    var notchStyle: Bool
    var onSelect: (TerminalSession) -> Void
    var onClose: (TerminalSession) -> Void
    var onNew: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(store.sessions) { session in
                TerminalTab(
                    label: session.title.isEmpty ? session.folderName : session.title,
                    ended: session.state != .running,
                    active: session.id == store.active?.id && !store.showingPicker,
                    onSelect: { onSelect(session) },
                    onClose: { onClose(session) }
                )
            }
            Button(action: onNew) {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New terminal (⌘T)")
        }
        .padding(.horizontal, 10)
        .padding(.top, notchStyle ? 4 : 0)
        .padding(.bottom, 6)
        .frame(height: notchStyle ? 38 : 34)
    }
}

private struct TerminalTab: View {
    var label: String
    var ended: Bool
    var active: Bool
    var onSelect: () -> Void
    var onClose: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovered ? 1 : 0.5)
            .help("Close tab (⌘W)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .foregroundStyle(active || hovered ? .primary : .secondary)
        .opacity(ended ? 0.55 : 1)
        .background(
            active ? Color.primary.opacity(0.14) : (hovered ? Color.primary.opacity(0.07) : .clear),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
        .help(label)
    }
}

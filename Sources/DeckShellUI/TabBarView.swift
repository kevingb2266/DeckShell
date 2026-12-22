import DeckShellCore
import SwiftUI

/// Compact tab strip across the top of the workspace, in the spirit of Safari's.
struct TabBarView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showNewTabMenu = false

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                        TabChip(tab: tab, isSelected: tab.id == model.selectedTabID)
                            .onTapGesture { model.selectTab(at: index) }
                        if index < model.tabs.count - 1 {
                            Rectangle()
                                .fill(Color.primary.opacity(0.07))
                                .frame(width: 1, height: 16)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
            newTabButton
        }
        .frame(height: DeckShellTheme.tabHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        // Keep clear of the window buttons when the sidebar is hidden.
        .padding(.leading, model.sidebarCollapsed ? 76 : 0)
    }

    private var newTabButton: some View {
        Menu {
            if model.hostStore.hosts.isEmpty {
                Text("No servers yet")
                Button("Add Server…") { model.presentNewHost = true }
            } else {
                ForEach(model.hostStore.hosts) { host in
                    Button {
                        model.open(host: host, protocolType: host.protocolType)
                    } label: {
                        Label("\(host.shortLabel) (\(host.protocolType.displayName))", systemImage: host.protocolType.symbolName)
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .foregroundStyle(.secondary)
        .fixedSize()
        .padding(.trailing, 12)
        .help("New Tab")
    }
}

/// A single tab: protocol icon, title, status light and a close button.
private struct TabChip: View {
    @ObservedObject var tab: SessionTab
    let isSelected: Bool
    @State private var hovering = false
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: tab.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? DeckShellTheme.accent : Color.secondary)
            Text(tab.title)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            Circle()
                .fill(tab.status == .connecting ? Color.clear : tab.status.color)
                .frame(width: 6, height: 6)
                .overlay {
                    if tab.status == .connecting {
                        PulsingDot()
                    }
                }
                .help(statusHelp)
            closeButton
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .frame(maxWidth: 220)
        .frame(height: 27)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? Color(nsColor: .controlBackgroundColor) : (hovering ? Color.primary.opacity(0.05) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? Color.primary.opacity(0.08) : Color.clear)
        )
        .shadow(color: isSelected ? .black.opacity(0.06) : .clear, radius: 2, y: 1)
        .padding(.vertical, (DeckShellTheme.tabHeight - 27) / 2)
        .padding(.horizontal, 2)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Close Tab") { model.close(tab: tab) }
            Button("Close Other Tabs") {
                for other in model.tabs where other.id != tab.id { model.close(tab: other) }
            }
            Divider()
            Button("Reconnect") { reconnect() }
        }
    }

    @ViewBuilder
    private var closeButton: some View {
        Button {
            model.close(tab: tab)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .frame(width: 16, height: 16)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .opacity(isSelected || hovering ? 1 : 0)
        .help("Close ⌘W")
    }

    private var statusHelp: String {
        switch tab.status {
        case .idle: return "Not connected"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .closed: return "Disconnected"
        case .failed: return "Connection failed"
        }
    }

    /// Reopening the same host replaces the tab with a fresh session.
    private func reconnect() {
        let host = tab.host
        model.close(tab: tab)
        model.open(host: host, protocolType: host.protocolType)
    }
}

/// Small animated dot shown while a session is connecting.
struct PulsingDot: View {
    @State private var animating = false

    var body: some View {
        Circle()
            .fill(Color(nsColor: .systemBlue))
            .frame(width: 6, height: 6)
            .scaleEffect(animating ? 1 : 0.5)
            .opacity(animating ? 1 : 0.5)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    animating = true
                }
            }
    }
}

import AppKit
import DeckShellCore
import DeckShellTerminal
import SwiftUI

/// An SSH server tab: one login. The terminal is the tab; a button opens the SFTP browser of
/// the same login in a window of its own, so both can be used at the same time.
struct SSHSessionView: View {
    @ObservedObject var tab: SessionTab
    @ObservedObject var controller: TerminalSessionController
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            bar
            TerminalTabView(controller: controller, settings: settings)
        }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(tab.status.color)
                .frame(width: 7, height: 7)
            Text(controller.host.endpointDescription)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button(action: openFiles) {
                Label("SFTP", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .tint(DeckShellTheme.accent)
            .disabled(tab.files == nil && controller.phase != .connected)
            .help("Open this server's files in a window")
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
    }

    private func openFiles() {
        if tab.files == nil { AppServices.model?.attachFiles(to: tab) }
        guard tab.files != nil else { return }
        openWindow(id: AppModel.sftpWindowID, value: tab.id)
    }
}

/// The SFTP window of an SSH tab: that tab's file browser at full size. It uses the login
/// of the tab, so it closes together with it.
public struct SFTPWindowView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let tabID: UUID

    public init(tabID: UUID) {
        self.tabID = tabID
    }

    private var tab: SessionTab? { model.tabs.first { $0.id == tabID } }

    public var body: some View {
        if let tab, let files = tab.files {
            HSplitView {
                LocalBrowserView(controller: files)
                    .frame(minWidth: 260, idealWidth: 380)
                FileBrowserView(controller: files)
                    .frame(minWidth: 380)
            }
            .frame(minWidth: 680, minHeight: 360)
            .background(WindowTitle(title: "\(tab.host.shortLabel) \u{2014} SFTP"))
        } else {
            // The tab is gone; nothing is left to show here.
            Color(nsColor: .windowBackgroundColor)
                .task { dismiss() }
        }
    }
}

/// Sets the title of the window that holds this view.
private struct WindowTitle: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> TitleView {
        TitleView(title: title)
    }

    func updateNSView(_ view: TitleView, context: Context) {
        view.window?.title = title
    }

    final class TitleView: NSView {
        let title: String

        init(title: String) {
            self.title = title
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            title = ""
            super.init(coder: coder)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.title = title
        }
    }
}

/// The terminal of an SSH tab: it fills the pane, a collapsible snippet bar sits underneath.
struct TerminalTabView: View {
    @ObservedObject var controller: TerminalSessionController
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                SSHTerminalWrapper(
                    session: controller,
                    fontSize: settings.terminalFontSize,
                    theme: TerminalTheme(rawValue: settings.terminalTheme) ?? .deckShellDark
                )
                .ignoresSafeArea(.container, edges: .bottom)

                if case .connected = controller.phase {
                    EmptyView()
                } else {
                    SessionStateOverlay(state: sessionState, onRetry: retry, onClose: close)
                        .background(.ultraThinMaterial)
                }
            }
            QuickSnippetsBar(controller: controller, snippets: settings.snippets, isExpanded: $settings.snippetsExpanded)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var sessionState: SessionStateOverlay.State {
        switch controller.phase {
        case .idle, .connecting:
            return .connecting("Connecting to \(controller.host.endpointDescription)…")
        case .connected:
            return .connecting("")
        case .failed(let message):
            return .failed(message)
        case .closed:
            return .closed(controller.closedReason)
        }
    }

    private func retry() {
        guard let model = AppServices.model, let tab = model.tabs.first(where: { $0.host.id == controller.host.id && $0.host.protocolType == .ssh }) else { return }
        let host = tab.host
        model.close(tab: tab)
        model.open(host: host, protocolType: .ssh)
    }

    private func close() {
        if let model = AppServices.model, let tab = model.tabs.first(where: { $0.host.id == controller.host.id && $0.host.protocolType == .ssh }) {
            model.close(tab: tab)
        }
    }
}

/// Message shown over a workspace while it connects, or after it failed or ended.
struct SessionStateOverlay: View {
    enum State {
        case connecting(String)
        case failed(String)
        case closed(String)

        var symbol: String {
            switch self {
            case .connecting: return "antenna.radiowaves.left.and.right"
            case .failed: return "exclamationmark.triangle.fill"
            case .closed: return "power"
            }
        }

        var tint: Color {
            switch self {
            case .connecting: return DeckShellTheme.accent
            case .failed: return .red
            case .closed: return .orange
            }
        }
    }

    let state: State
    let onRetry: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.12))
                    .frame(width: 76, height: 76)
                if case .connecting = state {
                    ProgressView()
                        .controlSize(.large)
                        .tint(tint)
                } else {
                    Image(systemName: state.symbol)
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(tint)
                }
            }
            Text(headline)
                .font(.system(size: 17, weight: .semibold))
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .textSelection(.enabled)
            HStack(spacing: 10) {
                if case .connecting = state {
                    EmptyView()
                } else {
                    Button("Reconnect", action: onRetry)
                        .buttonStyle(.borderedProminent)
                        .tint(DeckShellTheme.accent)
                    Button("Close Tab", action: onClose)
                }
            }
            .padding(.top, 4)
        }
        .padding(30)
    }

    private var headline: String {
        switch state {
        case .connecting: return "Connecting"
        case .failed: return "Connection failed"
        case .closed: return "Session Ended"
        }
    }

    private var detail: String {
        switch state {
        case .connecting(let text): return text
        case .failed(let message), .closed(let message): return message
        }
    }

    private var tint: Color { state.tint }
}

/// Bottom bar with one-click commands for the current terminal.
struct QuickSnippetsBar: View {
    @ObservedObject var controller: TerminalSessionController
    let snippets: [QuickSnippet]
    @Binding var isExpanded: Bool

    private let barHeight: CGFloat = 34

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        Image(systemName: "bolt.badge.clock")
                            .font(.system(size: 11))
                        Text("Snippets")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(height: barHeight)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Hide the snippet bar" : "Show the snippet bar")

                if isExpanded {
                    Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1, height: 16)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(snippets) { snippet in
                                SnippetButton(snippet: snippet, controller: controller) {
                                    controller.send(command: snippet.command)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
            }
            .frame(height: barHeight)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

private struct SnippetButton: View {
    let snippet: QuickSnippet
    let controller: TerminalSessionController
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(snippet.label)
                .font(.system(size: 11))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(hovering ? DeckShellTheme.accent.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(snippet.command)  (click to send and run)")
        .contextMenu {
            Button("Send Without Return") { controller.send(Data(snippet.command.utf8)) }
            Button("Copy Command") { NSPasteboard.general.setString(snippet.command, forType: .string) }
        }
    }
}

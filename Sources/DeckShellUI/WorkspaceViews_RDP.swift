import AppKit
import DeckShellCore
import DeckShellRDP
import SwiftUI

/// An RDP tab: a slim toolbar over the remote desktop.
struct RDPTabView: View {
    @ObservedObject var controller: RDPSessionController

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack {
                RDPDesktopView(session: controller)
                switch controller.phase {
                case .connecting, .idle:
                    SessionStateOverlay(state: .connecting("Connecting to \(controller.host.endpointDescription)…"), onRetry: {}, onClose: {})
                        .background(.regularMaterial)
                case .failed(let message):
                    SessionStateOverlay(state: .failed(message), onRetry: retry, onClose: close)
                        .background(.regularMaterial)
                case .closed:
                    SessionStateOverlay(state: .closed(controller.message ?? "Disconnected"), onRetry: retry, onClose: close)
                        .background(.regularMaterial)
                case .connected:
                    EmptyView()
                }
            }
        }
        .background(Color.black)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if controller.phase == .connected {
                    Text("\(Int(controller.desktopSize.width)) × \(Int(controller.desktopSize.height))")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()

            Picker("⌘ Key", selection: $controller.commandKeyIsWindows) {
                Text("⌘ as Ctrl").tag(false)
                Text("⌘ as Win").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 212)
            .help("What the Command key does in the remote Windows session")

            Button {
                controller.sendControlAltDelete()
            } label: {
                Text("Ctrl+Alt+Del")
            }
            .disabled(controller.phase != .connected)
            Button {
                NSApp.sendAction(#selector(NSWindow.toggleFullScreen(_:)), to: NSApp.keyWindow, from: nil)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .help("Full Screen ⌃⌘F")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
    }

    private var statusColor: Color {
        switch controller.phase {
        case .idle, .connecting: return Color(nsColor: .systemBlue)
        case .connected: return Color(nsColor: .systemGreen)
        case .failed: return Color(nsColor: .systemRed)
        case .closed: return Color(nsColor: .systemOrange)
        }
    }

    private var statusText: String {
        switch controller.phase {
        case .idle, .connecting: return "Connecting"
        case .connected: return "Connected"
        case .failed: return "Connection failed"
        case .closed: return "Disconnected"
        }
    }

    private func retry() {
        guard let model = AppServices.model,
              let tab = model.tabs.first(where: { $0.host.id == controller.host.id && $0.host.protocolType == .rdp }) else { return }
        let host = tab.host
        model.close(tab: tab)
        model.open(host: host, protocolType: .rdp)
    }

    private func close() {
        if let model = AppServices.model,
           let tab = model.tabs.first(where: { $0.host.id == controller.host.id && $0.host.protocolType == .rdp }) {
            model.close(tab: tab)
        }
    }
}

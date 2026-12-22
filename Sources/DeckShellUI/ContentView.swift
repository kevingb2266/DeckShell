import DeckShellCore
import SwiftUI

/// Main window: collapsible sidebar on the left, tab strip and the active workspace on the right.
public struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            if !model.sidebarCollapsed {
                HostSidebarView()
                    .frame(width: DeckShellTheme.sidebarWidth)
                    .background(SidebarBackground())
                    .transition(.move(edge: .leading))
            }

            VStack(spacing: 0) {
                TabBarView()
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                WorkspaceView()
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .animation(.easeOut(duration: 0.18), value: model.sidebarCollapsed)
        .frame(minWidth: 780, minHeight: 480)
        .toolbar { toolbarContent }
        .sheet(isPresented: $model.presentNewHost) {
            HostFormSheet(host: nil)
                .environmentObject(model)
        }
        .sheet(item: $model.editingHost) { host in
            HostFormSheet(host: host)
                .environmentObject(model)
        }
        .sheet(isPresented: $model.presentSettings) {
            SettingsView(settings: model.settings)
                .environmentObject(model)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                model.toggleSidebar()
            } label: {
                Label("Show or Hide Sidebar", systemImage: "sidebar.leading")
            }
            .help("Show or Hide Sidebar ⌃⌘S")
        }
    }
}

/// Picks the view for the selected tab, or the welcome page when there is none.
private struct WorkspaceView: View {
    @EnvironmentObject private var model: AppModel

    public var body: some View {
        ZStack {
            if let tab = model.selectedTab {
                switch tab.kind {
                case .terminal(let controller):
                    SSHSessionView(tab: tab, controller: controller, settings: model.settings)
                        .id(tab.id)
                case .files(let controller):
                    FileBrowserView(controller: controller)
                        .id(tab.id)
                case .desktop(let controller):
                    RDPTabView(controller: controller)
                        .id(tab.id)
                }
            } else {
                WelcomeView()
            }

            if let notice = model.notice {
                VStack {
                    NoticeBanner(notice: notice) { model.notice = nil }
                    Spacer()
                }
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.notice)
    }
}

/// A small floating message under the tab strip.
struct NoticeBanner: View {
    let notice: AppModel.Notice
    let dismiss: () -> Void

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            Text(notice.text)
                .lineLimit(2)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(notice.isError ? Color.red.opacity(0.25) : Color.clear))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .padding(.horizontal, 16)
        .zIndex(1)
    }
}

/// Real `NSVisualEffectView` so the sidebar blurs like a native one.
struct SidebarBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

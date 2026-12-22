import AppKit
import DeckShellCore
import DeckShellUI
import SwiftUI

/// Application delegate: the About panel and nothing else.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func showAboutPanel() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let credits = NSMutableAttributedString(
            string: "A lightweight, native macOS workbench for remote work\nSSH · SFTP / FTP · RDP\n\nReleased under the Apache License 2.0",
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "DeckShell",
            .applicationVersion: "Version \(version) (\(build))",
            .credits: credits,
            .version: version,
        ])
    }
}

@main
struct DeckShellApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel(settings: AppSettings(), hostStore: HostStore())

    var body: some Scene {
        WindowGroup("DeckShell") {
            ContentView()
                .environmentObject(model)
                .onAppear {
                    AppServices.model = model
                    AppPaths.ensureDirectory()
                }
                .sheet(isPresented: $model.presentNewTab) {
                    NewTabSheet().environmentObject(model)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))

        WindowGroup("SFTP", id: AppModel.sftpWindowID, for: UUID.self) { tabID in
            SFTPWindowView(tabID: tabID.wrappedValue ?? UUID())
                .environmentObject(model)
        }
        .defaultSize(width: 920, height: 600)

        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About DeckShell") { appDelegate.showAboutPanel() }
                Button("Settings…") { model.presentSettings = true }
                    .keyboardShortcut(",")
                Divider()
                }
            CommandGroup(replacing: .appSettings) {}

            CommandGroup(replacing: .newItem) {
                Button("Add Server…") { model.presentNewHost = true }
                    .keyboardShortcut("n")
                Button("New Tab…") { model.presentNewTab = true }
                    .keyboardShortcut("t")
            }
            CommandGroup(replacing: .saveItem) {}

            CommandMenu("Tabs") {
                Button("Close Tab") { model.closeCurrentTab() }
                    .keyboardShortcut("w")
                Button("Show Next Tab") { model.selectNeighbour(step: 1) }
                    .keyboardShortcut("]")
                Button("Show Previous Tab") { model.selectNeighbour(step: -1) }
                    .keyboardShortcut("[")
                Divider()
                ForEach(1 ... 9, id: \.self) { index in
                    Button("Go to Tab \(index)") { model.selectTab(at: index - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(index)")))
                        .disabled(model.tabs.count < index)
                }
            }

            CommandMenu("Terminal") {
                Button("Bigger Font") { changeFontSize(by: 1) }
                    .keyboardShortcut("+")
                Button("Smaller Font") { changeFontSize(by: -1) }
                    .keyboardShortcut("-")
                Button("Reset Font Size") { model.settings.terminalFontSize = 13 }
                    .keyboardShortcut("0")
            }

            CommandGroup(after: .sidebar) {
                Button("Show or Hide Sidebar") { model.toggleSidebar() }
                    .keyboardShortcut("s", modifiers: [.control, .command])
            }
        }
    }

    private func changeFontSize(by delta: Double) {
        model.settings.terminalFontSize = min(24, max(9, model.settings.terminalFontSize + delta))
    }
}

/// "New tab": pick a saved host to open.
struct NewTabSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var hosts: [HostConfig] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let all = model.hostStore.hosts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return trimmed.isEmpty ? all : all.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) || $0.address.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search servers", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit {
                        if let first = hosts.first { openTab(first) }
                    }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            .padding(16)

            if hosts.isEmpty {
                VStack(spacing: 8) {
                    Text(query.isEmpty ? "No saved servers" : "No matching servers")
                        .foregroundStyle(.secondary)
                    Button("Add Server…") {
                        dismiss()
                        model.presentNewHost = true
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(hosts) { host in
                    HStack(spacing: 10) {
                        Image(systemName: host.protocolType.symbolName)
                            .foregroundStyle(DeckShellTheme.accent)
                            .frame(width: 20)
                        Text(host.shortLabel)
                        Text("\(host.protocolType.displayName) · \(host.address):\(host.port)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .tag(host)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { openTab(host) }
                }
                .listStyle(.inset)
                .frame(minHeight: 300)
            }
        }
        .frame(width: 480, height: 380)
    }

    private func openTab(_ host: HostConfig) {
        model.open(host: host, protocolType: host.protocolType)
        dismiss()
    }
}

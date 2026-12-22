import AppKit
import DeckShellCore
import DeckShellTerminal
import SwiftUI
import UniformTypeIdentifiers

/// Preferences: terminal, transfers and the about box with third-party licences.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings: AppSettings
    @State private var tab = "Terminal"
    @State private var newSnippetLabel = ""
    @State private var newSnippetCommand = ""

    init(settings: AppSettings) {
        _settings = ObservedObject(wrappedValue: settings)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Terminal").tag("Terminal")
                Text("Servers").tag("Servers")
                Text("Transfers").tag("Transfers")
                Text("About").tag("About")
            }
            .pickerStyle(.segmented)
            .frame(width: 330)
            .padding(.top, 16)
            .padding(.bottom, 4)

            Divider()
                .padding(.top, 12)

            .sheet(isPresented: $model.presentNewHost) {
                HostFormSheet(host: nil).environmentObject(model)
            }
            .sheet(item: $model.editingHost) { host in
                HostFormSheet(host: host).environmentObject(model)
            }

            switch tab {
            case "Servers": HostManagerPane()
            case "Terminal": terminalPane
            case "Transfers": transferPane
            default: aboutPane
            }
        }
        .frame(width: 560, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Saved connections

    /// Every saved host at a glance: what it is, where it points and how it logs in.
    struct HostManagerPane: View {
        @EnvironmentObject private var model: AppModel
        @ObservedObject private var store: HostStore
        @State private var query = ""
        @State private var selectedID: UUID?

        init() {
            _store = ObservedObject(wrappedValue: AppServices.model?.hostStore ?? HostStore())
        }

        private var hosts: [HostConfig] {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            let all = model.hostStore.hosts.sorted {
                if $0.group != $1.group { return $0.group.localizedStandardCompare($1.group) == .orderedAscending }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            guard !trimmed.isEmpty else { return all }
            return all.filter {
                $0.name.localizedCaseInsensitiveContains(trimmed) || $0.address.localizedCaseInsensitiveContains(trimmed)
                    || $0.group.localizedCaseInsensitiveContains(trimmed) || $0.username.localizedCaseInsensitiveContains(trimmed)
            }
        }

        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("\(hosts.count) servers")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Filter by name, address, group or user", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 250)
                    Button { model.presentNewHost = true } label: { Image(systemName: "plus") }
                        .help("Add Server")
                    Button { edit() } label: { Image(systemName: "pencil") }
                        .disabled(selected == nil)
                        .help("Edit")
                    Button(role: .destructive) { remove() } label: { Image(systemName: "minus") }
                        .disabled(selected == nil)
                        .help("Delete")
                    Button("Connect") { connect() }
                        .buttonStyle(.borderedProminent)
                        .tint(DeckShellTheme.accent)
                        .disabled(selected == nil)
                }
                .padding(14)

                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)

                if hosts.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text(query.isEmpty ? "No saved servers" : "No matching servers")
                            .foregroundStyle(.secondary)
                        if query.isEmpty {
                            Button("Add Server") { model.presentNewHost = true }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(hosts) { host in
                                HostManagerRow(host: host, isSelected: selectedID == host.id)
                                    .onTapGesture { selectedID = host.id }
                                    .onTapGesture(count: 2) {
                                        selectedID = host.id
                                        model.open(host: host, protocolType: host.protocolType)
                                    }
                            }
                        }
                        .padding(6)
                    }
                }

                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                HStack {
                    Image(systemName: "key.viewfinder")
                    Text("Passwords are stored encrypted, with their key in the macOS Keychain. They are never exported.")
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Export…") { export() }
                        .disabled(model.hostStore.hosts.isEmpty)
                    Button("Import…") { importHosts() }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }

        private var selected: HostConfig? {
            model.hostStore.hosts.first { $0.id == selectedID }
        }

        private func edit() {
            guard let selected else { return }
            model.editingHost = selected
        }

        private func remove() {
            guard let selected else { return }
            model.hostStore.remove(selected)
            selectedID = nil
        }

        private func connect() {
            guard let selected else { return }
            model.open(host: selected, protocolType: selected.protocolType)
        }

        /// Saves the host list (without secrets) to a file the user picks.
        private func export() {
            let panel = NSSavePanel()
            panel.title = "Export Servers"
            panel.nameFieldStringValue = "DeckShell-hosts.json"
            panel.allowedContentTypes = [.json]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                try encoder.encode(model.hostStore.hosts).write(to: url, options: .atomic)
            } catch {
                model.show("Export failed: \(error.localizedDescription)", isError: true)
            }
        }

        /// Adds hosts from an exported file. Hosts that already exist (same address, port and
        /// user) are skipped, and new ones get fresh identifiers so they keep separate secrets.
        private func importHosts() {
            let panel = NSOpenPanel()
            panel.title = "Import Servers"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                let imported = try JSONDecoder().decode([HostConfig].self, from: Data(contentsOf: url))
                var added = 0
                for var host in imported {
                    let exists = model.hostStore.hosts.contains {
                        $0.address == host.address && $0.port == host.port && $0.username == host.username
                            && $0.protocolType == host.protocolType
                    }
                    guard !exists else { continue }
                    host.id = UUID()
                    model.hostStore.upsert(host)
                    added += 1
                }
                model.show("Imported \(added) servers (\(imported.count - added) already existed and were skipped)")
            } catch {
                model.show("Import failed: the file is not a server list exported by DeckShell", isError: true)
            }
        }
    }

    struct HostManagerRow: View {
        let host: HostConfig
        let isSelected: Bool
        @State private var hovering = false

        private var tint: Color { DeckShellTheme.color(for: host.tagColor) ?? DeckShellTheme.accent }

        var body: some View {
            HStack(spacing: 12) {
                Image(systemName: host.protocolType.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(tint.opacity(0.14)))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.shortLabel)
                            .font(.system(size: 13, weight: .medium))
                        Text(host.protocolType.displayName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                        if !host.group.isEmpty {
                            Text(host.group)
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Text("\(host.address):\(host.port)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Column(title: "User", value: host.username.isEmpty ? "—" : host.username)
                Column(title: "Authentication", value: host.authType == .privateKey ? "Private Key" : "Password")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? DeckShellTheme.accent.opacity(0.16) : (hovering ? Color.primary.opacity(0.045) : Color.clear))
            )
            .onHover { hovering = $0 }
        }

        private struct Column: View {
            let title: String
            let value: String

            var body: some View {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(value)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(width: 110, alignment: .leading)
            }
        }
    }

    // MARK: - Terminal

    private var terminalPane: some View {
        Form {
            LabeledContent("Font Size") {
                HStack(spacing: 10) {
                    Slider(value: $settings.terminalFontSize, in: 9 ... 24, step: 1)
                        .frame(width: 180)
                    Text("\(Int(settings.terminalFontSize)) pt")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                    Button("Default") { settings.terminalFontSize = 13 }
                }
            }
            LabeledContent("Theme") {
                Picker("", selection: $settings.terminalTheme) {
                    ForEach(TerminalTheme.allCases) { theme in
                        Text(theme.rawValue).tag(theme.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
            Section {
                snippetsEditor
            } header: {
                Text("Snippets")
            } footer: {
                Text("Clicking a snippet in the bar under the terminal sends the command to the current terminal and runs it.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var snippetsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(settings.snippets) { snippet in
                HStack(spacing: 8) {
                    Text(snippet.label)
                        .font(.system(size: 13))
                        .frame(width: 120, alignment: .leading)
                        .lineLimit(1)
                    Text(snippet.command)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button(role: .destructive) {
                        settings.snippets.removeAll { $0.id == snippet.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                }
            }
            HStack(spacing: 8) {
                TextField("Name", text: $newSnippetLabel)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                TextField("Command", text: $newSnippetCommand)
                    .textFieldStyle(.roundedBorder)
                Button {
                    let label = newSnippetLabel.trimmingCharacters(in: .whitespaces)
                    let command = newSnippetCommand.trimmingCharacters(in: .whitespaces)
                    guard !label.isEmpty, !command.isEmpty else { return }
                    settings.snippets.append(QuickSnippet(label: label, command: command))
                    newSnippetLabel = ""
                    newSnippetCommand = ""
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .disabled(newSnippetLabel.isEmpty || newSnippetCommand.isEmpty)
                Button("Restore Defaults") { settings.snippets = QuickSnippet.defaults }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Transfers

    private var transferPane: some View {
        Form {
            Stepper("\(settings.maxConcurrentTransfers) at a time", value: $settings.maxConcurrentTransfers, in: 1 ... 8)
            Toggle("Verify FTPS / TLS certificates", isOn: $settings.verifyCertificates)
            Toggle("Show hidden files by default", isOn: $settings.showHiddenFiles)
            Section {
                LabeledContent("Downloads go to") {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle")
                        Text("Downloads folder")
                    }
                    .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Double-click a file or drag it to the Finder to download it to Downloads. For folders and multiple items, use “Download To…” to choose a location.")
            }
            Section {
                Button("Forget All Known Server Fingerprints") {
                    model.knownHosts.allKeys.forEach { model.knownHosts.forget(host: $0.0, port: $0.1) }
                }
            } footer: {
                Text("Fingerprints remembered on the first connection to SSH, SFTP and RDP servers. After clearing them, the next connection asks again.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    // MARK: - About

    private var aboutPane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 68, height: 68)
                    .background(
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .fill(LinearGradient(colors: [DeckShellTheme.accent.opacity(0.95), DeckShellTheme.accent.opacity(0.6)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    )
                Text("DeckShell")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("A lightweight, native macOS workbench for remote work")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 18)
            .padding(.bottom, 18)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Third-Party Components")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .tracking(0.5)
                    Spacer()
                    Button("View Full License Notices") { showNotices() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(ThirdParty.components, id: \.name) { component in
                            HStack(alignment: .firstTextBaseline) {
                                Text(component.name)
                                    .frame(width: 190, alignment: .leading)
                                Text(component.license)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 150, alignment: .leading)
                                Text(component.purpose)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            .font(.system(size: 11))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 190)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 18)

            Divider()
            HStack {
                Text("DeckShell is released under the Apache License 2.0")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
    }

    /// Opens the bundled notices file, falling back to the one in the repository.
    private func showNotices() {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ThirdPartyNotices.md")
        let candidates = [bundled, URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ThirdPartyNotices.md")]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Components DeckShell is built from. Keep in sync with `Scripts/build-deps.sh`.
enum ThirdParty {
    struct Component: Identifiable {
        let name: String
        let license: String
        let purpose: String
        var id: String { name }
    }

    static let components: [Component] = [
        Component(name: "SwiftTerm", license: "MIT", purpose: "Terminal rendering"),
        Component(name: "Citadel", license: "MIT", purpose: "SSH / SFTP client"),
        Component(name: "SwiftNIO / SwiftNIO SSH / SwiftNIO SSL", license: "Apache 2.0", purpose: "Networking and SSH protocol"),
        Component(name: "swift-crypto / swift-asn1 / BigInt / swift-log", license: "Apache 2.0 / MIT", purpose: "Cryptography and utilities"),
        Component(name: "FreeRDP / WinPR", license: "Apache 2.0", purpose: "RDP protocol"),
        Component(name: "OpenSSL 3", license: "Apache 2.0", purpose: "Cryptography backend of FreeRDP"),
        Component(name: "libcurl (macOS system library)", license: "curl license", purpose: "FTP / FTPS"),
    ]
}

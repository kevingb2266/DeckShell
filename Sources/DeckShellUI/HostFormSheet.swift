import DeckShellCore
import SwiftUI

/// Create or edit a server. Switching the protocol fills in its default port and swaps in
/// the options that only apply to that protocol.
struct HostFormSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var draft: HostConfig
    @State private var password = ""
    @State private var passphrase = ""
    @State private var showPassword = false
    @State private var portText: String
    /// The port put in by the app itself; the user's own edit is what counts as a choice.
    @State private var automaticPort: String?
    @State private var portWasEdited = false
    @State private var errorMessage: String?
    @FocusState private var focus: FieldFocus?
    private let isNew: Bool

    private enum FieldFocus { case address, port, user, password, key, passphrase, name, group, sftpFolder }

    init(host: HostConfig?) {
        isNew = host == nil
        let host = host ?? HostConfig(name: "", group: "", address: "")
        _draft = State(initialValue: host)
        _portText = State(initialValue: String(host.port))
        _automaticPort = State(initialValue: String(host.port))
    }

    private var usesKey: Bool {
        draft.authType == .privateKey && draft.protocolType.supportsKeyAuth
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Picker("Protocol", selection: $draft.protocolType) {
                        ForEach(ConnectionProtocol.selectable) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    generalSection
                    authenticationSection
                    if draft.protocolType == .rdp { rdpSection }
                    otherSection
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 20)
            }
            footer
        }
        .frame(width: 460, height: 680)
        .onChange(of: draft.protocolType) { _, newValue in
            if !portWasEdited { setAutomaticPort(newValue.defaultPort) }
            if !newValue.supportsKeyAuth { draft.authType = .password }
        }
        .onChange(of: draft.ftpSecurity) { _, newValue in
            if !portWasEdited, let port = newValue.defaultPort { setAutomaticPort(port) }
        }
        .onChange(of: portText) { _, newValue in
            let digits = newValue.filter(\.isNumber)
            if digits != newValue {
                portText = digits
            } else if newValue != automaticPort {
                portWasEdited = true
            }
        }
    }

    private func setAutomaticPort(_ port: Int) {
        automaticPort = String(port)
        portText = String(port)
    }

    // MARK: - Layout

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: draft.protocolType.symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DeckShellTheme.accent)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(DeckShellTheme.accent.opacity(0.14)))
            Text(isNew ? "Add Server" : "Edit Server")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 16)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private var generalSection: some View {
        section("General") {
            InputBox(symbol: "desktopcomputer", focused: focus == .address) {
                TextField("IP or Hostname", text: $draft.address)
                    .focused($focus, equals: .address)
            }
            HStack(spacing: 12) {
                Text("\(draft.protocolType.displayName) Port")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                InputBox(symbol: nil, focused: focus == .port) {
                    TextField("Port", text: $portText)
                        .focused($focus, equals: .port)
                }
                .frame(width: 110)
            }
            InputBox(symbol: "person", focused: focus == .user) {
                TextField("User", text: $draft.username)
                    .focused($focus, equals: .user)
            }
            if draft.protocolType == .ftp {
                HStack {
                    Text("Security")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Security", selection: $draft.ftpSecurity) {
                        ForEach(FTPSecurityMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 260)
                }
            }
        }
    }

    private var authenticationSection: some View {
        section("Authentication") {
            if draft.protocolType.supportsKeyAuth {
                Picker("Authentication", selection: $draft.authType) {
                    ForEach([AuthenticationType.password, .privateKey], id: \.self) { type in
                        Text(type.displayName).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if usesKey {
                InputBox(symbol: "key", focused: focus == .key) {
                    TextField("Private key", text: $draft.privateKeyPath, prompt: Text("~/.ssh/id_ed25519"))
                        .focused($focus, equals: .key)
                    Button("Choose") { chooseKey() }
                        .buttonStyle(.plain)
                        .foregroundStyle(DeckShellTheme.accent)
                }
                InputBox(symbol: "lock", focused: focus == .passphrase) {
                    SecureField(passphrase.isEmpty && !isNew ? "Saved. Leave empty to keep it." : "Passphrase (optional)",
                                text: $passphrase)
                        .focused($focus, equals: .passphrase)
                }
            } else {
                InputBox(symbol: "lock", focused: focus == .password) {
                    Group {
                        if showPassword {
                            TextField(passwordTitle, text: $password)
                        } else {
                            SecureField(passwordTitle, text: $password)
                        }
                    }
                    .focused($focus, equals: .password)
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(showPassword ? "Hide the password" : "Show the password")
                }
            }
        }
    }

    private var passwordTitle: String {
        password.isEmpty && !isNew ? "Saved. Leave empty to keep it." : "Password"
    }

    private var rdpSection: some View {
        section("Remote Desktop") {
            HStack {
                Text("Resolution")
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Resolution", selection: $draft.rdpDisplay) {
                    ForEach(RDPDisplay.presets, id: \.self) { display in
                        Text(display.displayName).tag(display)
                    }
                }
                .labelsHidden()
                .frame(width: 260)
            }
            Picker("Color Depth", selection: $draft.rdpColorDepth) {
                ForEach(RDPColorDepth.allCases) { depth in
                    Text(depth.displayName).tag(depth)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle("Skip certificate check", isOn: $draft.rdpSkipCertificateCheck)
                .toggleStyle(.switch)
        }
    }

    private var otherSection: some View {
        section("Other") {
            InputBox(symbol: "tag", focused: focus == .name) {
                TextField("Name (optional)", text: $draft.name)
                    .focused($focus, equals: .name)
            }
            InputBox(symbol: "folder", focused: focus == .group) {
                TextField("Group", text: $draft.group)
                    .focused($focus, equals: .group)
                if !groups.isEmpty {
                    Menu {
                        ForEach(groups, id: \.self) { name in
                            Button(name) { draft.group = name }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Choose an existing group")
                }
            }
            if draft.protocolType == .ssh {
                InputBox(symbol: "arrow.up.arrow.down", focused: focus == .sftpFolder) {
                    TextField("SFTP start folder (optional)", text: $draft.remotePath)
                        .focused($focus, equals: .sftpFolder)
                }
            }
            HStack(spacing: 10) {
                Text("Tag")
                    .foregroundStyle(.secondary)
                TagColorPicker(selection: $draft.tagColor)
            }
        }
    }

    private var groups: [String] {
        Array(Set(model.hostStore.hosts.map(\.group))).filter { !$0.isEmpty }.sorted()
    }

    private var footer: some View {
        HStack {
            if !isNew {
                Button("Delete", role: .destructive, action: deleteHost)
            }
            Spacer()
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 12))
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? "Add" : "Save", action: save)
                .buttonStyle(.borderedProminent)
                .tint(DeckShellTheme.accent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    // MARK: - Actions

    private func save() {
        var host = draft
        host.name = host.name.trimmingCharacters(in: .whitespaces)
        host.address = host.address.trimmingCharacters(in: .whitespaces)
        host.group = host.group.trimmingCharacters(in: .whitespaces)
        host.username = host.username.trimmingCharacters(in: .whitespaces)
        if host.name.isEmpty { host.name = host.address }
        guard !host.address.isEmpty else {
            errorMessage = "Enter the server address"
            return
        }
        guard let port = Int(portText), (1 ... 65535).contains(port) else {
            errorMessage = "Port must be 1 to 65535"
            return
        }
        host.port = port
        guard !host.username.isEmpty else {
            errorMessage = "Enter the user name"
            return
        }
        if host.authType == .privateKey {
            host.privateKeyPath = NSString(string: host.privateKeyPath).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: host.privateKeyPath) else {
                errorMessage = "Private key file not found"
                return
            }
        }

        // Secrets only change when something was typed; an empty field keeps what is saved.
        do {
            if !password.isEmpty || isNew { try KeychainService.setPassword(password, account: host.secretAccount) }
            if !passphrase.isEmpty || isNew { try KeychainService.setPassword(passphrase, account: host.passphraseAccount) }
        } catch {
            errorMessage = error is KeychainService.AccessError
                ? "Keychain access was denied, so the password was not saved"
                : "Could not save the password"
            return
        }

        model.hostStore.upsert(host)
        dismiss()
        model.show(isNew ? "Added server “\(host.shortLabel)”" : "Saved server “\(host.shortLabel)”")
    }

    private func deleteHost() {
        model.hostStore.remove(draft)
        dismiss()
        model.show("Deleted server “\(draft.shortLabel)”")
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Private Key"
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            draft.privateKeyPath = url.path
        }
    }
}

/// A wide input box: an optional icon on the left, the field in the middle, and a tinted
/// border while the field has the keyboard focus.
private struct InputBox<Content: View>: View {
    let symbol: String?
    var focused: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 10) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
            }
            content()
        }
        .font(.system(size: 14))
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(focused ? DeckShellTheme.accent : Color.primary.opacity(0.12), lineWidth: focused ? 1.5 : 1)
        )
    }
}

/// Row of colour dots for the server tag.
private struct TagColorPicker: View {
    @Binding var selection: TagColor

    var body: some View {
        HStack(spacing: 6) {
            ForEach(TagColor.allCases) { color in
                Button {
                    selection = color
                } label: {
                    ZStack {
                        if let tint = DeckShellTheme.color(for: color) {
                            Circle().fill(tint)
                        } else {
                            Circle().fill(Color(nsColor: .controlBackgroundColor))
                                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [2, 2])))
                        }
                        if selection == color {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(color == .none ? Color.secondary : .white)
                        }
                    }
                    .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .help(color.displayName)
            }
        }
    }
}

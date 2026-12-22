import Citadel
import Combine
import DeckShellCore
import DeckShellFileTransfer
import DeckShellRDP
import DeckShellSSH
import DeckShellTerminal
import Foundation
import NIO
import NIOSSH
import SwiftUI

/// Visual constants shared by every screen.
public enum DeckShellTheme {
    /// Brand accent: a deep sea teal, used for selection, focus and the mark.
    public static let accent = Color(red: 0.10, green: 0.58, blue: 0.62)
    static let accentNS = NSColor(red: 0.10, green: 0.58, blue: 0.62, alpha: 1)
    static let sidebarWidth: CGFloat = 236
    static let tabHeight: CGFloat = 38
    static let cornerRadius: CGFloat = 8

    public static func color(for tag: TagColor) -> Color? {
        tag.systemColorName.flatMap { NSColor(named: $0) }.map(Color.init)
    }
}

/// Connection state of a tab, shown as a light in the tab strip.
enum TabStatus: Equatable {
    case idle
    case connecting
    case connected
    /// The session ended normally.
    case closed
    case failed

    var color: Color {
        switch self {
        case .idle: return Color(nsColor: .tertiaryLabelColor)
        case .connecting: return Color(nsColor: .systemBlue)
        case .connected: return Color(nsColor: .systemGreen)
        case .closed: return Color(nsColor: .systemOrange)
        case .failed: return Color(nsColor: .systemRed)
        }
    }
}

/// What a tab is showing.
enum SessionKind {
    case terminal(TerminalSessionController)
    case files(FileBrowserController)
    case desktop(RDPSessionController)
}

/// One entry in the tab strip, wrapping the controller of its session.
@MainActor
public final class SessionTab: Identifiable, ObservableObject {
    public let id = UUID()
    let host: HostConfig
    let kind: SessionKind
    /// SFTP browser sharing this tab's login (SSH only), created when first shown.
    @Published var files: FileBrowserController?
    /// Whether the SFTP window of this tab is open.
    @Published var filesVisible = false
    @Published private(set) var title: String
    @Published private(set) var status: TabStatus = .connecting
    private var cancellables: Set<AnyCancellable> = []

    var symbolName: String { host.protocolType.symbolName }

    init(host: HostConfig, kind: SessionKind) {
        self.host = host
        self.kind = kind
        title = host.shortLabel

        switch kind {
        case .terminal(let controller):
            controller.$title.receive(on: RunLoop.main).sink { [weak self] in self?.title = $0 }.store(in: &cancellables)
            controller.$phase.receive(on: RunLoop.main).sink { [weak self] phase in
                guard let self else { return }
                switch phase {
                case .idle, .connecting: self.status = .connecting
                case .connected: self.status = .connected
                case .failed: self.status = .failed
                case .closed: self.status = .closed
                }
            }.store(in: &cancellables)
        case .files(let controller):
            controller.$path.sink { [weak self] in
            let name = ($0 as NSString).lastPathComponent
            self?.title = name.isEmpty ? "/" : name
        }.store(in: &cancellables)
            controller.$state.sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .idle, .connecting: self.status = .connecting
                case .ready: self.status = .connected
                case .failed: self.status = .failed
                }
            }.store(in: &cancellables)
        case .desktop(let controller):
            controller.$phase.sink { [weak self] phase in
                guard let self else { return }
                switch phase {
                case .idle, .connecting: self.status = .connecting
                case .connected: self.status = .connected
                case .failed: self.status = .failed
                case .closed: self.status = .closed
                }
            }.store(in: &cancellables)
        }
    }

    func close() async {
        switch kind {
        case .terminal(let controller):
            await files?.disconnect()
            await controller.disconnect()
        case .files(let controller): await controller.disconnect()
        case .desktop(let controller): controller.disconnect()
        }
    }
}

/// The whole application state: hosts, open tabs, settings.
@MainActor
public final class AppModel: ObservableObject {
    /// Identifier of the scene that shows an SSH tab's SFTP browser in its own window.
    public static let sftpWindowID = "sftp"

    public let settings: AppSettings
    public let hostStore: HostStore
    public let knownHosts = KnownHostsStore()

    @Published public var tabs: [SessionTab] = []
    @Published public var selectedTabID: UUID?
    @Published public var sidebarCollapsed: Bool
    @Published public var editingHost: HostConfig?
    @Published public var presentNewHost = false
    @Published public var presentSettings = false
    @Published public var presentNewTab = false
    /// Message shown as a transient banner at the top of the content area.
    @Published public var notice: Notice?

    public struct Notice: Equatable, Identifiable {
        public let id = UUID()
        let text: String
        let isError: Bool
    }

    public init(settings: AppSettings, hostStore: HostStore) {
        self.settings = settings
        self.hostStore = hostStore
        sidebarCollapsed = settings.sidebarCollapsed
    }

    var selectedTab: SessionTab? {
        tabs.first { $0.id == selectedTabID }
    }

    // MARK: - Tabs

    public func open(host: HostConfig, protocolType: ConnectionProtocol) {
        // A rebuilt app has to be allowed once before the Keychain gives out the key again.
        // Without the saved password nothing can connect, so say what happened and stop here.
        do {
            _ = try KeychainService.secret(account: host.secretAccount)
            _ = try KeychainService.secret(account: host.passphraseAccount)
        } catch {
            show("Saved passwords could not be read: Keychain access was denied. Try again and choose Allow.", isError: true)
            return
        }
        if let existing = tabs.first(where: { $0.host.id == host.id && $0.host.protocolType == protocolType }) {
            selectedTabID = existing.id
            return
        }
        let target = host.protocolType == protocolType ? host : { var copy = host; copy.protocolType = protocolType; return copy }()
        let kind = makeSession(for: target)
        let tab = SessionTab(host: target, kind: kind)
        tabs.append(tab)
        selectedTabID = tab.id
    }

    func close(tab: SessionTab) {
        Task { await tab.close() }
        tabs.removeAll { $0.id == tab.id }
        if selectedTabID == tab.id {
            // Move to the neighbour on the right, like every browser does.
            selectedTabID = tabs.first?.id
        }
    }

    public func closeCurrentTab() {
        if let tab = selectedTab { close(tab: tab) }
    }

    public func selectNeighbour(step: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        let next = (index + step + tabs.count) % max(tabs.count, 1)
        selectedTabID = tabs[next].id
    }

    public func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedTabID = tabs[index].id
    }

    private func makeSession(for host: HostConfig) -> SessionKind {
        let password = KeychainService.password(account: host.secretAccount)
        let passphrase = KeychainService.password(account: host.passphraseAccount)
        switch host.protocolType {
        case .ssh, .sftp:
            return .terminal(TerminalSessionController(host: host, password: password, passphrase: passphrase, hostKeyDelegate: HostKeyPrompt(host: host, store: knownHosts)))
        case .ftp:
            return .files(FileBrowserController(host: host, password: password, passphrase: passphrase, hostKeyPrompt: HostKeyPrompt(host: host, store: knownHosts), settings: settings))
        case .rdp:
            return .desktop(RDPSessionController(host: host, password: password, knownHosts: knownHosts))
        }
    }

    /// Adds the SFTP pane to an SSH tab. It runs over the tab's existing login, which is
    /// therefore kept open even after the shell ends.
    func attachFiles(to tab: SessionTab) {
        guard case .terminal(let controller) = tab.kind, let connection = controller.sharedConnection else { return }
        if let existing = tab.files {
            // Only a failed browser is replaced; a working one is reused.
            guard case .failed = existing.state else { return }
            tab.files = nil
            Task { await existing.disconnect() }
        }
        controller.shareConnection()
        let files = FileBrowserController(host: tab.host, password: nil, passphrase: nil,
                                          hostKeyPrompt: HostKeyPrompt(host: tab.host, store: knownHosts), settings: settings)
        files.start(over: connection)
        tab.files = files
    }

    public func toggleSidebar() {
        sidebarCollapsed.toggle()
        settings.sidebarCollapsed = sidebarCollapsed
    }

    func show(_ text: String, isError: Bool = false) {
        notice = Notice(text: text, isError: isError)
        if !isError {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if self?.notice?.text == text { self?.notice = nil }
            }
        }
    }
}

/// Commands reach the model through this, since SwiftUI commands have no environment.
@MainActor
public enum AppServices {
    public weak static var model: AppModel?
}

/// Decides whether an SSH / SFTP server may be used: remembered keys pass silently, new or
/// changed keys are shown to the user in an alert (trust on first use).
struct HostKeyPrompt: NIOSSHClientServerAuthenticationDelegate {
    let host: String
    let port: Int
    let store: KnownHostsStore

    init(host: HostConfig, store: KnownHostsStore) {
        self.host = host.address
        self.port = host.port
        self.store = store
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        var buffer = ByteBufferAllocator().buffer(capacity: 512)
        hostKey.write(to: &buffer)
        let fingerprint = KnownHostsStore.fingerprint(of: Data(buffer.readableBytesView))

        switch store.lookup(host: host, port: port, fingerprint: fingerprint) {
        case .trusted:
            validationCompletePromise.succeed(())
        case .unknown:
            let accepted = DispatchQueue.main.sync { Self.ask(host: host, port: port, fingerprint: fingerprint, changed: false) }
            if accepted {
                store.trust(host: host, port: port, fingerprint: fingerprint)
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(DeckShellError("The server's host key was rejected"))
            }
        case .changed:
            let accepted = DispatchQueue.main.sync { Self.ask(host: host, port: port, fingerprint: fingerprint, changed: true) }
            if accepted {
                store.trust(host: host, port: port, fingerprint: fingerprint)
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(DeckShellError("The server's host key was rejected"))
            }
        }
    }

    /// Runs on the main thread; the networking thread waits for the answer.
    private static func ask(host: String, port: Int, fingerprint: String, changed: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = changed ? .critical : .warning
        if changed {
            alert.messageText = "The server's identity has changed"
            alert.informativeText = """
                The host key of \(host):\(port) differs from the recorded one. The server may have been reinstalled, or the connection may be intercepted.

                Current fingerprint: \(fingerprint)

                Continue only if the server has really changed its key.
                """
        } else {
            alert.messageText = "The server's identity cannot be confirmed"
            alert.informativeText = """
                This is the first connection to \(host):\(port). The server's public key fingerprint is:

                \(fingerprint)

                Check the fingerprint, then choose “Trust and Connect”.
                """
        }
        alert.addButton(withTitle: changed ? "Connect Anyway" : "Trust and Connect")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

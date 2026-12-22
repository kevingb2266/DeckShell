import AppKit
import Combine
import DeckShellCore
import DeckShellSSH
import Foundation
import NIOSSH
import os

/// Connection progress and output volume. Never screen contents.
private let sessionLog = Logger(subsystem: "com.deckshell.macos", category: "terminal")

/// Colour themes for the terminal. All dark ones share the system palette for the
/// 16 ANSI colours and only differ in background, text, caret and selection.
public enum TerminalTheme: String, CaseIterable, Identifiable {
    case deckShellDark = "DeckShell Dark"
    case oneDark = "One Dark"
    case dracula = "Dracula"
    case nord = "Nord"
    case solarizedDark = "Solarized Dark"
    case light = "Light"

    public var id: String { rawValue }

    public var isDark: Bool { self != .light }

    public struct Palette {
        let background: NSColor
        let foreground: NSColor
        let caret: NSColor
        let selection: NSColor
    }

    public var palette: Palette {
        func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
            NSColor(
                calibratedRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
        switch self {
        case .deckShellDark:
            return Palette(background: rgb(0x141821), foreground: rgb(0xD6DEEB), caret: rgb(0x5EEAD4), selection: rgb(0x2C3A52, alpha: 0.9))
        case .oneDark:
            return Palette(background: rgb(0x282C34), foreground: rgb(0xABB2BF), caret: rgb(0x528BFF), selection: rgb(0x3E4451, alpha: 0.9))
        case .dracula:
            return Palette(background: rgb(0x282A36), foreground: rgb(0xF8F8F2), caret: rgb(0xBD93F9), selection: rgb(0x44475A, alpha: 0.9))
        case .nord:
            return Palette(background: rgb(0x2E3440), foreground: rgb(0xD8DEE9), caret: rgb(0x88C0D0), selection: rgb(0x434C5E, alpha: 0.9))
        case .solarizedDark:
            return Palette(background: rgb(0x002B36), foreground: rgb(0x93A1A1), caret: rgb(0xB58900), selection: rgb(0x073642, alpha: 0.9))
        case .light:
            return Palette(background: rgb(0xFFFFFF), foreground: rgb(0x1F2328), caret: rgb(0x0F766E), selection: rgb(0xB4D8FE, alpha: 0.9))
        }
    }
}

/// Owns one SSH tab: the connection, the shell channel and the state the UI binds to.
@MainActor
public final class TerminalSessionController: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case connecting
        case connected
        /// Connection or authentication failed; the message is shown over the terminal area.
        case failed(String)
        /// The remote session ended.
        case closed
    }

    public let host: HostConfig
    @Published public private(set) var phase: Phase = .idle
    /// Tab title: the host name until the remote shell reports one.
    @Published public private(set) var title: String

    private let password: String?
    private let passphrase: String?
    private let hostKeyDelegate: NIOSSHClientServerAuthenticationDelegate

    private var connection: SSHConnection?
    private var shell: SSHShell?
    /// Set once something else (the SFTP pane) uses the connection: it then outlives the shell.
    private var connectionIsShared = false

    /// The authenticated connection, for further channels opened in the same tab.
    public var sharedConnection: SSHConnection? { connection }

    /// Keeps the connection open after the shell ends; the tab closes it in the end.
    public func shareConnection() {
        connectionIsShared = true
    }

    /// Puts keyboard focus back into the terminal.
    public func focusTerminal() {
        guard case .connected = phase else { return }
        terminalView?.takeFocus()
    }
    private weak var terminalView: TerminalViewView?

    // Output arriving on the networking thread is coalesced here and flushed on the main thread.
    nonisolated(unsafe) private var pendingOutput = Data()
    nonisolated(unsafe) private var flushScheduled = false
    nonisolated(unsafe) private var firstOutputLogged = false
    nonisolated(unsafe) private var totalOutput = 0
    nonisolated(unsafe) private var nextOutputReport = 4096
    private var firstFeedLogged = true
    private let outputLock = NSLock()

    public init(
        host: HostConfig,
        password: String?,
        passphrase: String?,
        hostKeyDelegate: NIOSSHClientServerAuthenticationDelegate
    ) {
        self.host = host
        self.password = password
        self.passphrase = passphrase
        self.hostKeyDelegate = hostKeyDelegate
        title = host.shortLabel
    }

    /// Connects and asks for a shell. Safe to call once per controller.
    public func start() {
        guard phase == .idle else { return }
        phase = .connecting
        title = host.shortLabel

        Task { [weak self] in
            guard let self else { return }
            let host = self.host
            let password = self.password
            let passphrase = self.passphrase
            let hostKeyDelegate = self.hostKeyDelegate
            do {
                let connection = try await SSHConnection.connect(
                    host: host, password: password, passphrase: passphrase, hostKeyDelegate: hostKeyDelegate
                )
                self.connection = connection
                let size = await self.terminalView?.terminalSize() ?? (cols: 120, rows: 36, pixelWidth: 0, pixelHeight: 0)
                sessionLog.notice("Signed in, opening a shell of \(size.cols) x \(size.rows)")
                let shell = try await connection.openShell(
                    cols: size.cols, rows: size.rows, pixelWidth: size.pixelWidth, pixelHeight: size.pixelHeight,
                    onOutput: { [weak self] data in self?.enqueueOutput(data) },
                    onEnd: { [weak self] error in
                        Task { @MainActor [weak self] in self?.finish(error: error) }
                    }
                )
                self.shell = shell
                if case .connecting = self.phase { self.phase = .connected }
                sessionLog.notice("Shell opened, waiting for output")
            } catch {
                let message = (error as? SSHError)?.message ?? error.localizedDescription
                self.phase = .failed(message)
            }
        }
    }

    /// The view calls this once it is on screen so the PTY starts with the right size.
    public func attach(_ view: TerminalViewView) {
        terminalView = view
        sessionLog.notice("Terminal view attached")
    }

    public func send(_ data: Data) {
        guard let shell else { return }
        Task { try? await shell.write(data) }
    }

    /// Appends a newline so a snippet actually runs.
    public func send(command: String) {
        send(Data((command + "\n").utf8))
    }

    /// Terminal size reported by SwiftTerm whenever its grid changes.
    public func terminalDidResize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) {
        Task { await shell?.resize(cols: cols, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight) }
    }

    public func setRemoteTitle(_ newTitle: String) {
        guard !newTitle.isEmpty else { return }
        title = newTitle
    }

    public func disconnect() async {
        await shell?.close()
        await connection?.close()
        if case .failed = phase {} else { phase = .closed }
    }

    private func finish(error: Error?) {
        sessionLog.notice("Shell ended: \(error.map { String(describing: $0) } ?? "no error")")
        shell = nil
        if !connectionIsShared {
            Task { await connection?.close() }
            connection = nil
        }
        guard case .failed = phase else {
            phase = .closed
            closedReason = error.map { ($0 as? SSHError)?.message ?? $0.localizedDescription } ?? "Connection closed"
            return
        }
    }

    /// Why the session ended, shown in the overlay once it is closed.
    @Published public private(set) var closedReason: String = ""

    nonisolated private func enqueueOutput(_ data: Data) {
        outputLock.lock()
        pendingOutput.append(data)
        if !firstOutputLogged {
            firstOutputLogged = true
            sessionLog.notice("First output received: \(data.count) bytes")
        }
        totalOutput += data.count
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        outputLock.unlock()
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.flushOutput() } }
    }

    private func flushOutput() {
        outputLock.lock()
        let data = pendingOutput
        pendingOutput.removeAll(keepingCapacity: true)
        flushScheduled = false
        outputLock.unlock()
        guard !data.isEmpty else { return }
        if terminalView == nil {
            sessionLog.error("Output arrived but no terminal view is attached")
            return
        }
        terminalView?.feed(data)
        // Values are read into locals first: inside a log string they would need `self.`
        let viewState = terminalView?.diagnosticState ?? "no view"
        let received = totalOutput
        if firstFeedLogged {
            firstFeedLogged = false
            sessionLog.notice("Fed the first \(data.count) bytes to the terminal view; \(viewState)")
        }
        if received > nextOutputReport {
            sessionLog.notice("Output so far: \(received) bytes; \(viewState)")
            nextOutputReport = received + 4096
        }
    }
}

/// The narrow slice of SwiftTerm's `TerminalView` the controller relies on,
/// so the controller stays testable without a real view.
public protocol TerminalViewView: AnyObject {
    func feed(_ data: Data)
    func terminalSize() -> (cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int)?
    /// Makes the view the keyboard focus.
    func takeFocus()
    /// Size, content amount and visibility of the view, for the log.
    var diagnosticState: String { get }
}

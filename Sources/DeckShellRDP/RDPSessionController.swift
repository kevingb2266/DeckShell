import AppKit
import Combine
import CRDPBridge
import DeckShellCore
import Foundation

/// Owns one RDP tab: the native bridge, connection state and the view size it was opened with.
///
/// "Dynamic resolution" works by opening the session at the current view size and, when the
/// window is resized, reconnecting at the new size after a short pause. That works with every
/// Windows version, unlike the Display Control channel which needs extra server support.
@MainActor
public final class RDPSessionController: NSObject, ObservableObject {
    public enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        /// The session ended normally or was closed by the user.
        case closed
    }

    public let host: HostConfig
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var message: String?
    @Published public private(set) var desktopSize: CGSize = .zero

    /// Where Command is sent. Flipped from the session toolbar.
    @Published public var commandKeyIsWindows = false

    /// Set by the desktop view: receives each new frame and the area that changed.
    public var onFrame: ((CGImage, CGRect) -> Void)?

    private let password: String?
    private let knownHosts: KnownHostsStore?
    private var bridge: RDPBridge?
    private var viewSize: CGSize = .zero
    private var reconnectWorkItem: DispatchWorkItem?
    private var userClosed = false

    public init(host: HostConfig, password: String?, knownHosts: KnownHostsStore?) {
        self.host = host
        self.password = password
        self.knownHosts = knownHosts
        super.init()
    }

    public func start(viewSize: CGSize) {
        guard phase == .idle else { return }
        self.viewSize = viewSize
        userClosed = false
        phase = .connecting
        message = nil

        let configuration = RDPConfiguration()
        configuration.host = host.address
        configuration.port = UInt(host.port)
        configuration.username = host.username.isEmpty ? nil : host.username
        configuration.password = password
        configuration.domain = nil

        if host.rdpDisplay.isDynamic {
            let pixels = Self.desktopPixels(for: viewSize)
            configuration.width = Int(pixels.width)
            configuration.height = Int(pixels.height)
        } else {
            configuration.width = host.rdpDisplay.width
            configuration.height = host.rdpDisplay.height
        }
        configuration.colorDepth = host.rdpColorDepth.rawValue
        configuration.skipCertificateVerification = host.rdpSkipCertificateCheck
        configuration.desktopBackground = true
        configuration.fontSmoothing = true
        configuration.desktopComposition = true

        let bridge = RDPBridge(delegate: self)
        self.bridge = bridge
        bridge.connect(with: configuration)
    }

    /// Size of the remote desktop for a view of `size` points, on a Retina display.
    nonisolated static func desktopPixels(for size: CGSize) -> CGSize {
        let scale = min(NSScreen.main?.backingScaleFactor ?? 2, 2)
        let width = Int((size.width * scale / 2).rounded(.down) * 2)
        let height = Int((size.height * scale / 2).rounded(.down) * 2)
        return CGSize(
            width: min(max(width, 1024), 4096),
            height: min(max(height, 768), 2160)
        )
    }

    /// Called by the view whenever its bounds change.
    public func viewDidChangeSize(_ size: CGSize) {
        viewSize = size
        guard host.rdpDisplay.isDynamic, phase == .connected, size.width > 0, size.height > 0 else { return }
        let wanted = Self.desktopPixels(for: size)
        guard abs(wanted.width - desktopSize.width) >= 96 || abs(wanted.height - desktopSize.height) >= 96 else { return }

        // Wait for the resize to settle before reconnecting.
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .connected else { return }
            self.bridge?.disconnect()
            self.pendingReconnectSize = size
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private var pendingReconnectSize: CGSize?

    public func disconnect() {
        userClosed = true
        reconnectWorkItem?.cancel()
        if phase == .connecting || phase == .connected {
            bridge?.disconnect()
        } else {
            phase = .closed
        }
    }

    public func synchronizeToggles() {
        // KBD_SYNC_CAPS_LOCK = 0x04, KBD_SYNC_NUM_LOCK = 0x02
        let flags = NSEvent.modifierFlags
        bridge?.synchronizeToggles(flags.contains(.capsLock) ? 0x04 | 0x02 : 0x02)
    }

    public func sendControlAltDelete() {
        // Ctrl (0x1D), Alt (0x38), Delete (0x53, extended).
        bridge?.sendChord([0x1D, 0x38, 0x1_0053])
    }

    // MARK: - Input forwarding (called by the desktop view on the main thread)

    public func sendMouse(flags: UInt, x: UInt, y: UInt) { bridge?.sendMouseEvent(flags, x: x, y: y) }
    public func sendScanCode(_ code: UInt, extended: Bool, down: Bool) { bridge?.sendScanCode(code, extended: extended, down: down) }
    public func sendUnicode(_ character: Unicode.Scalar, down: Bool) { bridge?.sendUnicode(UInt16(character.value), down: down) }
    public func releaseAllKeys() { bridge?.releaseAllKeys() }
}

// MARK: - RDPBridgeDelegate (called on the main thread unless noted)

extension RDPSessionController: RDPBridgeDelegate {
    public func rdpBridge(_ bridge: RDPBridge, didChange state: RDPState, message: String?) {
        switch state {
        case .connecting:
            phase = .connecting
            self.message = nil
        case .connected:
            phase = .connected
            self.message = nil
        case .disconnected:
            if userClosed {
                phase = .closed
            } else if let size = pendingReconnectSize {
                pendingReconnectSize = nil
                phase = .idle
                start(viewSize: size)
            } else if phase == .connecting {
                phase = .failed(message ?? "Could not connect to the remote desktop")
                self.message = message
            } else {
                phase = .closed
                self.message = message
            }
        default:
            break
        }
    }

    public func rdpBridge(_ bridge: RDPBridge, didResizeTo width: Int, height: Int) {
        desktopSize = CGSize(width: width, height: height)
    }

    public func rdpBridge(_ bridge: RDPBridge, didUpdate frameImage: CGImage, dirtyRect: CGRect) {
        onFrame?(frameImage, dirtyRect)
    }

    /// Runs on the session thread. Trusted certificates are remembered like SSH host keys.
    public func rdpBridge(_ bridge: RDPBridge, acceptCertificateWithHost host: String, commonName: String?,
                          issuer: String?, fingerprint: String?) -> Int {
        if let knownHosts, let fingerprint {
            switch knownHosts.lookup(host: host, port: Int(self.host.port), fingerprint: fingerprint) {
            case .trusted: return 1
            case .changed: return 0 // a changed key is never accepted silently
            case .unknown: break
            }
        }
        return Self.askCertificate(host: host, commonName: commonName, issuer: issuer, fingerprint: fingerprint)
    }

    public func rdpBridge(_ bridge: RDPBridge, didReceiveLogonInfo info: String) {
        message = info
    }

    /// Blocks the calling (session) thread until the user answers the alert on the main thread.
    nonisolated private static func askCertificate(host: String, commonName: String?, issuer: String?,
                                                   fingerprint: String?) -> Int {
        let sema = DispatchSemaphore(value: 0)
        var answer = 0
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "The certificate of the remote desktop could not be verified"
            alert.informativeText = """
                The identity of \(host) cannot be confirmed. Its certificate fingerprint is:
                \(fingerprint ?? "(unknown)")

                Subject: \(commonName ?? "(unknown)")
                Issuer: \(issuer ?? "(unknown)")
                """
            alert.addButton(withTitle: "Trust")
            alert.addButton(withTitle: "Connect Once")
            alert.addButton(withTitle: "Reject")
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            switch response {
            case .alertFirstButtonReturn: answer = 1
            case .alertSecondButtonReturn: answer = 2
            default: answer = 0
            }
            sema.signal()
        }
        sema.wait()
        return answer
    }
}

import Foundation

/// Protocols DeckShell can talk to.
public enum ConnectionProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case ssh
    case sftp
    case ftp
    case rdp

    public var id: String { rawValue }

    /// Port used unless the user picks another one.
    public var defaultPort: Int {
        switch self {
        case .ssh, .sftp: return 22
        case .ftp: return 21
        case .rdp: return 3389
        }
    }

    public var displayName: String {
        switch self {
        case .ssh: return "SSH"
        case .sftp: return "SFTP"
        case .ftp: return "FTP"
        case .rdp: return "RDP"
        }
    }

    /// SF Symbol shown in the sidebar, the tab strip and empty states.
    public var symbolName: String {
        switch self {
        case .ssh: return "terminal"
        case .sftp: return "arrow.up.arrow.down.square"
        case .ftp: return "network"
        case .rdp: return "display"
        }
    }

    /// Whether the protocol is carried by an SSH connection (credentials live in Keychain as SSH ones).
    /// Protocols offered when a server is added. SFTP is not one of them: it is opened
    /// inside the server's SSH session.
    public static var selectable: [ConnectionProtocol] { [.ssh, .ftp, .rdp] }

    public var usesSSHTransport: Bool { self == .ssh || self == .sftp }

    /// Whether the protocol authenticates with a password only.
    public var supportsKeyAuth: Bool { usesSSHTransport }
}

/// How a host is authenticated.
public enum AuthenticationType: String, Codable, CaseIterable, Identifiable, Sendable {
    case password
    case privateKey

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .password: return "Password"
        case .privateKey: return "Private Key"
        }
    }
}

/// Tag colour used to tint a host in the sidebar.
public enum TagColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, red, orange, yellow, green, teal, blue, purple, pink, gray

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .teal: return "Cyan"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .pink: return "Pink"
        case .gray: return "Gray"
        }
    }

    /// System colour name understood by `Color(_:())` in SwiftUI / `NSColor` in AppKit.
    public var systemColorName: String? {
        switch self {
        case .none: return nil
        case .red: return "systemRed"
        case .orange: return "systemOrange"
        case .yellow: return "systemYellow"
        case .green: return "systemGreen"
        case .teal: return "systemTeal"
        case .blue: return "systemBlue"
        case .purple: return "systemPurple"
        case .pink: return "systemPink"
        case .gray: return "systemGray"
        }
    }
}

/// Colour depth requested for an RDP session.
public enum RDPColorDepth: Int, Codable, CaseIterable, Identifiable, Sendable {
    case high = 32
    case medium = 24
    case low = 16

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .high: return "Highest (32-bit)"
        case .medium: return "High (24-bit)"
        case .low: return "Medium (16-bit)"
        }
    }
}

/// Desktop size used when opening an RDP session.
public struct RDPDisplay: Codable, Equatable, Sendable, Hashable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// Follow the window size instead of a fixed resolution.
    public static let fitToWindow = RDPDisplay(width: 0, height: 0)
    public static let presets: [RDPDisplay] = [
        .fitToWindow,
        RDPDisplay(width: 1280, height: 720),
        RDPDisplay(width: 1366, height: 768),
        RDPDisplay(width: 1440, height: 900),
        RDPDisplay(width: 1920, height: 1080),
        RDPDisplay(width: 2560, height: 1440),
    ]

    public var isDynamic: Bool { width <= 0 || height <= 0 }

    public var displayName: String {
        isDynamic ? "Fit to Window (dynamic resolution)" : "\(width) × \(height)"
    }
}

/// Security mode for an FTP connection.
public enum FTPSecurityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case plain
    case explicitTLS
    case implicitTLS

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .plain: return "Plain FTP"
        case .explicitTLS: return "Explicit FTPS (FTP over TLS)"
        case .implicitTLS: return "Implicit FTPS"
        }
    }

    public var defaultPort: Int? {
        switch self {
        case .plain: return nil
        case .explicitTLS: return nil
        case .implicitTLS: return 990
        }
    }
}

/// A saved host. Secrets are *never* stored here: `KeychainService` keeps them encrypted,
/// looked up with `secretAccount` and `passphraseAccount`.
public struct HostConfig: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var group: String
    public var address: String
    public var port: Int
    public var username: String
    public var authType: AuthenticationType
    /// Absolute path of the private key file, when `authType == .privateKey`.
    public var privateKeyPath: String
    /// When set, the key is used again for a second hop through this jump host.
    public var tagColor: TagColor
    public var notes: String

    // Protocol specific options.
    public var remotePath: String
    public var ftpSecurity: FTPSecurityMode
    public var rdpDisplay: RDPDisplay
    public var rdpColorDepth: RDPColorDepth
    /// Accept any RDP server certificate without asking (less secure, for lab machines).
    public var rdpSkipCertificateCheck: Bool

    /// Protocol is derived from the identifier's namespace so one host can be opened with
    /// several protocols: the sidebar lists one entry per host, the user picks the protocol
    /// in the form and each tab remembers the one it was opened with.
    public var protocolType: ConnectionProtocol

    public init(
        id: UUID = UUID(),
        name: String,
        group: String = "",
        address: String,
        port: Int? = nil,
        username: String = "",
        authType: AuthenticationType = .password,
        privateKeyPath: String = "",
        tagColor: TagColor = .none,
        notes: String = "",
        protocolType: ConnectionProtocol = .ssh,
        remotePath: String = "",
        ftpSecurity: FTPSecurityMode = .plain,
        rdpDisplay: RDPDisplay = .fitToWindow,
        rdpColorDepth: RDPColorDepth = .high,
        rdpSkipCertificateCheck: Bool = false
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.address = address
        self.port = port ?? protocolType.defaultPort
        self.username = username
        self.authType = authType
        self.privateKeyPath = privateKeyPath
        self.tagColor = tagColor
        self.notes = notes
        self.protocolType = protocolType
        self.remotePath = remotePath
        self.ftpSecurity = ftpSecurity
        self.rdpDisplay = rdpDisplay
        self.rdpColorDepth = rdpColorDepth
        self.rdpSkipCertificateCheck = rdpSkipCertificateCheck
    }

    /// Keychain account for the password of this host.
    public var secretAccount: String { "password:\(id.uuidString)" }

    /// Keychain account for the passphrase of this host's private key.
    public var passphraseAccount: String { "passphrase:\(id.uuidString)" }

    /// `user@host:port`, the way terminals and logs usually show it.
    public var endpointDescription: String {
        let user = username.isEmpty ? "" : "\(username)@"
        return "\(user)\(address):\(port)"
    }

    /// Short label used on tabs before the remote side reports a title.
    public var shortLabel: String { name.isEmpty ? address : name }
}

/// A command that can be sent to the terminal with one click.
public struct QuickSnippet: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var command: String

    public init(id: UUID = UUID(), label: String, command: String) {
        self.id = id
        self.label = label
        self.command = command
    }

    public static let defaults: [QuickSnippet] = [
        QuickSnippet(label: "System info", command: "uname -a"),
        QuickSnippet(label: "Disk usage", command: "df -h"),
        QuickSnippet(label: "Memory", command: "free -h"),
        QuickSnippet(label: "Top 10 processes", command: "ps aux --sort=-%mem | head -n 11"),
        QuickSnippet(label: "Current directory", command: "pwd && ls -lah"),
        QuickSnippet(label: "Follow log", command: "tail -f /var/log/syslog"),
        QuickSnippet(label: " Docker status", command: "docker ps -a"),
        QuickSnippet(label: "Service status", command: "systemctl --failed"),
    ]
}

/// Errors produced by DeckShell itself.
public struct DeckShellError: LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

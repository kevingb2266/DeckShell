import Combine
import CryptoKit
import Foundation

/// Where DeckShell keeps its files: `~/Library/Application Support/DeckShell/`.
public enum AppPaths {
    public static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("DeckShell", isDirectory: true)
    }

    public static func ensureDirectory() {
        try? FileManager.default.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
    }
}

/// Persists the host list as JSON. Only metadata lives here; see `HostConfig`.
@MainActor
public final class HostStore: ObservableObject {
    @Published public private(set) var hosts: [HostConfig] = [] {
        didSet { save() }
    }

    private let fileURL = AppPaths.applicationSupport.appendingPathComponent("hosts.json")
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public init() {
        load()
    }

    public var groups: [String] {
        Array(Set(hosts.map(\.group).filter { !$0.isEmpty })).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func host(id: UUID) -> HostConfig? {
        hosts.first { $0.id == id }
    }

    public func upsert(_ host: HostConfig) {
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
    }

    public func remove(_ host: HostConfig) {
        hosts.removeAll { $0.id == host.id }
        KeychainService.deleteSecrets(for: host)
    }

    /// Returns a copy with a fresh identifier and a derived name.
    public func duplicate(_ host: HostConfig) -> HostConfig? {
        var copy = host
        copy.id = UUID()
        copy.name = "\(host.name) copy"
        upsert(copy)
        if let password = KeychainService.password(account: host.secretAccount) {
            try? KeychainService.setPassword(password, account: copy.secretAccount)
        }
        if let passphrase = KeychainService.password(account: host.passphraseAccount) {
            try? KeychainService.setPassword(passphrase, account: copy.passphraseAccount)
        }
        return copy
    }

    private func load() {
        AppPaths.ensureDirectory()
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // SFTP used to be saved as a protocol of its own; it belongs to SSH now.
        hosts = ((try? decoder.decode([HostConfig].self, from: data)) ?? []).map { host in
            var host = host
            if host.protocolType == .sftp { host.protocolType = .ssh }
            return host
        }
    }

    private func save() {
        AppPaths.ensureDirectory()
        guard let data = try? encoder.encode(hosts) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Trust-on-first-use store for SSH and SFTP server fingerprints (like `known_hosts`).
public final class KnownHostsStore: @unchecked Sendable {
    /// `host:port` -> SHA256 fingerprint, base64 without padding.
    private var fingerprints: [String: String]
    private let fileURL: URL
    private let lock = NSLock()

    public init() {
        AppPaths.ensureDirectory()
        fileURL = AppPaths.applicationSupport.appendingPathComponent("known_hosts.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            fingerprints = decoded
        } else {
            fingerprints = [:]
        }
    }

    /// Three outcomes of looking a server up.
    public enum Lookup: Equatable, Sendable {
        /// Never seen before; ask the user.
        case unknown(fingerprint: String)
        /// Seen before and unchanged.
        case trusted
        /// Seen before with a different key — possibly a man in the middle.
        case changed(known: String, presented: String)
    }

    public func lookup(host: String, port: Int, fingerprint: String) -> Lookup {
        lock.lock(); defer { lock.unlock() }
        guard let known = fingerprints[key(host, port)] else { return .unknown(fingerprint: fingerprint) }
        return known == fingerprint ? .trusted : .changed(known: known, presented: fingerprint)
    }

    public func trust(host: String, port: Int, fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        fingerprints[key(host, port)] = fingerprint
        if let data = try? JSONEncoder().encode(fingerprints) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Every remembered `host` / `port` pair.
    public var allKeys: [(host: String, port: Int)] {
        lock.lock(); defer { lock.unlock() }
        return fingerprints.keys.compactMap { key in
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let port = Int(parts[1]) else { return nil }
            return (parts[0], port)
        }
    }

    public func forget(host: String, port: Int) {
        lock.lock(); defer { lock.unlock() }
        fingerprints.removeValue(forKey: key(host, port))
        if let data = try? JSONEncoder().encode(fingerprints) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Human readable fingerprint, e.g. `SHA256:nThbg6kXUpJWGl7E1IGOHspHsPAh9g2N5kP5FOWS3k0`.
    public static func fingerprint(of data: Data) -> String {
        "SHA256:" + Data(SHA256.hash(data: data)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    private func key(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }
}

/// User preferences backed by `UserDefaults`.
@MainActor
public final class AppSettings: ObservableObject {
    private static let suiteName = "com.deckshell.macos"
    private let defaults: UserDefaults

    @Published public var terminalFontSize: Double { didSet { defaults.set(terminalFontSize, forKey: "terminalFontSize") } }
    @Published public var terminalTheme: String { didSet { defaults.set(terminalTheme, forKey: "terminalTheme") } }
    @Published public var sidebarCollapsed: Bool { didSet { defaults.set(sidebarCollapsed, forKey: "sidebarCollapsed") } }
    @Published public var snippetsExpanded: Bool { didSet { defaults.set(snippetsExpanded, forKey: "snippetsExpanded") } }
    @Published public var showHiddenFiles: Bool { didSet { defaults.set(showHiddenFiles, forKey: "showHiddenFiles") } }
    @Published public var maxConcurrentTransfers: Int { didSet { defaults.set(maxConcurrentTransfers, forKey: "maxConcurrentTransfers") } }
    @Published public var verifyCertificates: Bool { didSet { defaults.set(verifyCertificates, forKey: "verifyCertificates") } }
    @Published public var snippets: [QuickSnippet] { didSet {
        if let data = try? JSONEncoder().encode(snippets) { defaults.set(data, forKey: "snippets") }
    } }

    public init() {
        // The app's own domain (named after its bundle identifier): a separate suite may not
        // reuse that name, macOS refuses it.
        defaults = .standard
        terminalFontSize = defaults.object(forKey: "terminalFontSize") as? Double ?? 13
        terminalTheme = defaults.string(forKey: "terminalTheme") ?? "DeckShell Dark"
        sidebarCollapsed = defaults.bool(forKey: "sidebarCollapsed")
        snippetsExpanded = defaults.object(forKey: "snippetsExpanded") as? Bool ?? true
        showHiddenFiles = defaults.bool(forKey: "showHiddenFiles")
        maxConcurrentTransfers = defaults.object(forKey: "maxConcurrentTransfers") as? Int ?? 3
        verifyCertificates = defaults.object(forKey: "verifyCertificates") as? Bool ?? true
        if let data = defaults.data(forKey: "snippets"),
           let decoded = try? JSONDecoder().decode([QuickSnippet].self, from: data) {
            snippets = decoded
        } else {
            snippets = QuickSnippet.defaults
        }
    }
}

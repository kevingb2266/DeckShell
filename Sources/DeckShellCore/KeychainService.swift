import CryptoKit
import Foundation
import Security

/// Keeps the secrets of DeckShell: SSH passwords, private key passphrases and FTP / RDP
/// passwords.
///
/// The Keychain holds exactly one item, a random 256-bit master key. The secrets themselves
/// are encrypted with that key (AES-256-GCM) and stored in `secrets.json` next to the host
/// list. So the Keychain is asked for one thing only, however many servers are saved.
///
/// The Keychain recognises an app by its signature. After the app is rebuilt, macOS asks
/// once for the Keychain password before it hands out the master key again.
public enum KeychainService {
    /// Keychain service identifier of the master key.
    public static let serviceName = "com.deckshell.keychain"

    /// The Keychain refused to hand out the master key (the user chose Deny, or the Keychain
    /// could not be opened). Stored secrets are untouched; nothing is replaced.
    public enum AccessError: LocalizedError {
        case denied

        public var errorDescription: String? {
            switch self {
            case .denied: return "Keychain access was denied"
            }
        }
    }

    public enum KeychainError: LocalizedError {
        case unexpectedStatus(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                if let text = SecCopyErrorMessageString(status, nil) as String? {
                    return text
                }
                return "Keychain operation failed (status \(status))"
            }
        }
    }

    private static let masterKeyAccount = "master-key"

    /// The encrypted secrets, by account. Replaceable, so tests can point it elsewhere.
    static var fileURL = AppPaths.applicationSupport.appendingPathComponent("secrets.json")
    /// Supplies the master key. Replaceable as well, so the file layer can be tested without a Keychain.
    static var masterKeyProvider: () throws -> SymmetricKey = loadOrCreateMasterKey

    private static let lock = NSLock()
    /// The master key, once it has been obtained. The Keychain is asked at most once per run;
    /// reading it again would bring the password dialog back after every rebuild.
    private static var cachedMasterKey: SymmetricKey?

    // MARK: - Secrets

    /// The secret saved for `account`, or `nil` when there is none or it can no longer be
    /// decrypted. Throws `AccessError.denied` when the Keychain will not give out the key.
    public static func secret(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }

        let entries = try readEntries()
        guard let boxed = entries[account] else { return nil }
        let key = try masterKeyProvider()
        // A secret that does not decrypt is of no use; it counts as not saved.
        guard let data = Data(base64Encoded: boxed),
              let sealed = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(sealed, using: key) else {
            return nil
        }
        return String(data: plain, encoding: .utf8)
    }

    /// Same as `secret(account:)`, for callers that have no way to report a refused Keychain.
    public static func password(account: String) -> String? {
        (try? secret(account: account)) ?? nil
    }

    /// Saves a secret, replacing any earlier one. An empty value removes it.
    public static func setPassword(_ password: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var entries = try readEntries()
        if password.isEmpty {
            entries.removeValue(forKey: account)
        } else {
            let key = try masterKeyProvider()
            let sealed = try AES.GCM.seal(Data(password.utf8), using: key)
            entries[account] = sealed.combined?.base64EncodedString()
        }
        try writeEntries(entries)
    }

    /// Removes the secret for `account`. Missing secrets are not an error.
    public static func deletePassword(account: String) {
        try? setPassword("", account: account)
    }

    /// Removes every secret that belongs to a host.
    public static func deleteSecrets(for host: HostConfig) {
        deletePassword(account: host.secretAccount)
        deletePassword(account: host.passphraseAccount)
    }

    // MARK: - Encrypted file

    /// Account → base64 of nonce, ciphertext and tag. A missing or unreadable file has no secrets.
    private static func readEntries() throws -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty,
              let entries = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return entries
    }

    private static func writeEntries(_ entries: [String: String]) throws {
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(entries).write(to: fileURL, options: .atomic)
        // Ciphertext or not: only this user may read it.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    // MARK: - Master key

    /// Reads the master key from the Keychain, creating it when there is none yet. Called with
    /// `lock` held, like everything that touches the key.
    private static func loadOrCreateMasterKey() throws -> SymmetricKey {
        if let cachedMasterKey { return cachedMasterKey }

        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: masterKeyAccount,
        ]

        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.unexpectedStatus(errSecDecode) }
            let key = SymmetricKey(data: data)
            cachedMasterKey = key
            return key
        case errSecItemNotFound:
            break
        default:
            throw AccessError.denied
        }

        // No key yet: this is a first save, or the key was removed and with it everything it
        // encrypted. A fresh key is the only way forward either way.
        var key = Data(count: 32)
        var randomStatus = errSecSuccess
        key.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { randomStatus = errSecParam; return }
            randomStatus = SecRandomCopyBytes(kSecRandomDefault, 32, address)
        }
        guard randomStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(randomStatus) }

        var item = base
        item[kSecValueData as String] = key
        item[kSecAttrLabel as String] = "DeckShell"
        var addStatus = SecItemAdd(item as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            addStatus = SecItemUpdate(base as CFDictionary, [kSecValueData as String: key] as CFDictionary)
        }
        guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        let created = SymmetricKey(data: key)
        cachedMasterKey = created
        return created
    }
}

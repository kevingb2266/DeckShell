import Foundation

/// One row of a remote directory listing.
public struct RemoteFileEntry: Identifiable, Equatable, Hashable, Sendable {
    public var name: String
    /// Absolute path on the server.
    public var path: String
    public var isDirectory: Bool
    public var isSymbolicLink: Bool
    public var size: UInt64
    /// POSIX permission bits, e.g. `0o755`.
    public var permissions: UInt32
    public var modified: Date?
    public var owner: String?
    public var group: String?

    public init(
        name: String, path: String, isDirectory: Bool, isSymbolicLink: Bool = false,
        size: UInt64 = 0, permissions: UInt32 = 0, modified: Date? = nil,
        owner: String? = nil, group: String? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.size = size
        self.permissions = permissions
        self.modified = modified
        self.owner = owner
        self.group = group
    }

    public var id: String { path }

    /// `rwxr-xr-x`, like `ls -l`.
    public var permissionString: String {
        let type: Character = isDirectory ? "d" : isSymbolicLink ? "l" : "-"
        var text = String(type)
        for bit in stride(from: 8, through: 0, by: -3) {
            text += permissions & UInt32(1 << (bit + 2)) != 0 ? "r" : "-"
            text += permissions & UInt32(1 << (bit + 1)) != 0 ? "w" : "-"
            text += permissions & UInt32(1 << bit) != 0 ? "x" : "-"
        }
        return text
    }

    /// Octal mode such as `755`, what `chmod` takes.
    public var octalMode: String { String(permissions & 0o7777, radix: 8) }

    public var formattedSize: String {
        guard !isDirectory else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(min(size, UInt64(Int64.max))), countStyle: .file)
    }

    public var isHidden: Bool { name.hasPrefix(".") }

    /// SF Symbol for the file type.
    public var symbolName: String {
        if isDirectory { return "folder.fill" }
        if isSymbolicLink { return "arrowshape.turn.up.left" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar": return "doc.zipper"
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "svg": return "photo"
        case "mp4", "mov", "mkv", "avi": return "film"
        case "mp3", "wav", "flac", "aac", "m4a": return "music.note"
        case "pdf": return "doc.richtext"
        case "sh", "py", "js", "ts", "swift", "go", "rs", "c", "cpp", "h", "java", "rb", "php": return "chevron.left.forwardslash.chevron.right"
        case "conf", "yaml", "yml", "json", "toml", "ini", "plist", "env", "cfg": return "gearshape"
        case "md", "txt", "log": return "doc.text"
        case "dmg", "iso", "app", "exe", "pkg": return "app.dashed"
        case "key", "pem", "crt", "cer": return "key"
        default: return "doc"
        }
    }
}

/// Reports transfer progress. Return `false` to cancel the transfer.
public typealias TransferProgress = @Sendable (_ transferred: Int64, _ total: Int64?) -> Bool

/// Everything a file browser needs from a remote file system, whatever the protocol.
public protocol FileTransferProtocol: AnyObject, Sendable {
    /// Short protocol name for logs and UI.
    var protocolName: String { get }

    /// Opens the session. Throws a `FileTransferError` with a user facing message on failure.
    func connect() async throws
    func disconnect() async
    var isConnected: Bool { get }

    /// The directory the server starts us in.
    func homeDirectory() async throws -> String
    /// Resolves `.` and `..` segments and relative paths.
    func canonicalPath(_ path: String) async throws -> String
    func listDirectory(_ path: String) async throws -> [RemoteFileEntry]
    func createDirectory(_ path: String) async throws
    func rename(from oldPath: String, to newPath: String) async throws
    /// Removes a file, or a directory together with everything inside it. The items the
    /// server refuses come back in the array instead of stopping the rest of the delete.
    func delete(_ entry: RemoteFileEntry) async -> [DeleteFailure]
    func setPermissions(_ path: String, mode: UInt32) async throws

    /// Copies a remote file to `localURL`. `progress` returning `false` cancels.
    func download(remotePath: String, to localURL: URL, progress: @escaping TransferProgress) async throws
    /// Copies a local file to `remotePath`, replacing it if it exists.
    func upload(localURL: URL, to remotePath: String, progress: @escaping TransferProgress) async throws
}

/// Joins a directory and a name the way both protocols expect (forward slashes).
public func joiningPaths(_ directory: String, _ name: String) -> String {
    if directory.hasSuffix("/") { return directory + name }
    return directory + "/" + name
}

/// Parent directory of an absolute remote path; the root is its own parent.
public func parentPath(of path: String) -> String? {
    let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    guard let slash = trimmed.lastIndex(of: "/") else { return nil }
    if slash == trimmed.startIndex { return "/" }
    return String(trimmed[..<slash])
}

/// Splits an absolute path into breadcrumb components.
public func pathComponents(of path: String) -> [(name: String, path: String)] {
    var result: [(String, String)] = []
    var current = ""
    for component in path.split(separator: "/", omittingEmptySubsequences: true) {
        current += "/" + component
        result.append((String(component), current))
    }
    return result
}

public struct FileTransferError: LocalizedError {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

/// One item the server would not delete.
public struct DeleteFailure: Identifiable, Sendable {
    public let entry: RemoteFileEntry
    /// One short line in plain words.
    public let reason: String

    public var id: String { entry.path }

    public init(entry: RemoteFileEntry, reason: String) {
        self.entry = entry
        self.reason = reason
    }

    /// Puts a transfer error into plain words for the delete summary.
    public static func reason(forMessage message: String) -> String {
        let text = message.lowercased()
        if text.contains("permission") || text.contains("access denied") {
            return "No permission. The item may belong to another user."
        }
        if text.contains("no_such_file") || text.contains("not found") || text.contains("does not exist") {
            return "It is no longer there."
        }
        return message
    }
}

/// Cancelling is signalled through this error.
public struct TransferCancelled: Error {}

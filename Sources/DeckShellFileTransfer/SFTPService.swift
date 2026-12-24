import Citadel
import DeckShellSSH
import Foundation
import NIO

/// `FileTransferProtocol` over the SSH `sftp` subsystem, using Citadel's `SFTPClient`.
///
/// Transfers keep several requests in flight at once (16 by default): each SFTP round
/// trip moves at most 32 KiB, so on a link with 50 ms latency a plain request/response
/// loop would top out around 600 KiB/s while this one is bound by bandwidth.
public final class SFTPService: FileTransferProtocol, @unchecked Sendable {
    public let protocolName = "SFTP"

    private static let chunkSize: UInt32 = 32_000
    private static let requestsInFlight = 16

    private let connection: SSHConnection
    private let lock = NSLock()
    private var client: SFTPClient?

    public init(connection: SSHConnection) {
        self.connection = connection
    }

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return client?.isActive == true
    }

    public func connect() async throws {
        do {
            let opened = try await connection.openSFTP()
            lock.lock(); client = opened; lock.unlock()
        } catch {
            throw Self.map(error)
        }
    }

    public func disconnect() async {
        lock.lock(); let current = client; client = nil; lock.unlock()
        try? await current?.close()
    }

    private var current: SFTPClient? {
        lock.lock(); defer { lock.unlock() }
        return client
    }

    // MARK: - Navigation

    public func homeDirectory() async throws -> String {
        try await withClient { try await $0.getRealPath(atPath: ".") }
    }

    public func canonicalPath(_ path: String) async throws -> String {
        let trimmed = path.isEmpty ? "." : path
        return try await withClient { try await $0.getRealPath(atPath: trimmed) }
    }

    public func listDirectory(_ path: String) async throws -> [RemoteFileEntry] {
        try await withClient { sftp in
            let names = try await sftp.listDirectory(atPath: path)
            return names.flatMap(\.components).map { Self.entry(for: $0, in: path) }
                .filter { $0.name != "." && $0.name != ".." }
                .sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
        }
    }

    public func createDirectory(_ path: String) async throws {
        try await withClient { try await $0.createDirectory(atPath: path) }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        try await withClient { try await $0.rename(at: oldPath, to: newPath) }
    }

    public func delete(_ entry: RemoteFileEntry) async -> [DeleteFailure] {
        // A link is removed like a file, whatever it points to; a real directory is emptied first.
        if entry.isDirectory && !entry.isSymbolicLink {
            let children: [RemoteFileEntry]
            do {
                children = try await listDirectory(entry.path)
            } catch {
                return [Self.failure(entry, error)]
            }
            var left: [DeleteFailure] = []
            for child in children {
                left += await delete(child)
            }
            // The folder is reported through what is still inside it.
            guard left.isEmpty else { return left }
            do {
                try await withClient { try await $0.rmdir(at: entry.path) }
            } catch {
                return [Self.failure(entry, error)]
            }
            return []
        }
        do {
            try await withClient { try await $0.remove(at: entry.path) }
        } catch {
            return [Self.failure(entry, error)]
        }
        return []
    }

    private static func failure(_ entry: RemoteFileEntry, _ error: Error) -> DeleteFailure {
        let message = (error as? FileTransferError)?.message ?? error.localizedDescription
        return DeleteFailure(entry: entry, reason: DeleteFailure.reason(forMessage: message))
    }

    public func setPermissions(_ path: String, mode: UInt32) async throws {
        var attributes = SFTPFileAttributes()
        attributes.permissions = mode
        try await withClient { try await $0.setAttributes(at: path, to: attributes) }
    }

    // MARK: - Transfers

    public func download(remotePath: String, to localURL: URL, progress: @escaping TransferProgress) async throws {
        let sftp = try currentClient()
        let file = try await sftp.openFile(filePath: remotePath, flags: .read)
        defer { Task { try? await file.close() } }

        let attributes = try? await file.readAttributes()
        let total = attributes?.size.flatMap { $0 <= UInt64(Int64.max) ? Int64($0) : nil }

        try? FileManager.default.removeItem(at: localURL)
        guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
            throw FileTransferError("Could not create the local file: \(localURL.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }
        if let total { try handle.truncate(atOffset: UInt64(total)) }
        let fd = handle.fileDescriptor
        let meter = TransferMeter(total: total, progress: progress)

        try await Self.pipelined(total: total, meter: meter) { offset, length in
            var buffer = try await file.read(from: offset, length: length)
            let count = buffer.readableBytes
            guard count > 0 else { return 0 }
            try buffer.withUnsafeReadableBytes { raw in
                try Self.writeFully(fd: fd, bytes: raw, at: off_t(offset))
            }
            return count
        }
        try meter.finish()
    }

    public func upload(localURL: URL, to remotePath: String, progress: @escaping TransferProgress) async throws {
        let sftp = try currentClient()
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let total = (attributes[.size] as? NSNumber)?.int64Value
        let fd = open(localURL.path, O_RDONLY)
        guard fd >= 0 else { throw FileTransferError("Could not read the local file: \(localURL.lastPathComponent)") }
        defer { close(fd) }

        let file = try await sftp.openFile(filePath: remotePath, flags: [.write, .create, .truncate])
        let meter = TransferMeter(total: total, progress: progress)
        do {
            try await Self.pipelined(total: total, meter: meter) { offset, length in
                var chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(length), alignment: 8)
                defer { chunk.deallocate() }
                var filled = 0
                while filled < Int(length) {
                    let n = pread(fd, chunk.baseAddress!.advanced(by: filled), Int(length) - filled, off_t(offset) + off_t(filled))
                    if n < 0 { throw FileTransferError("Could not read the local file") }
                    if n == 0 { break }
                    filled += n
                }
                guard filled > 0 else { return 0 }
                var buffer = ByteBufferAllocator().buffer(capacity: filled)
                buffer.writeBytes(UnsafeRawBufferPointer(chunk)[0 ..< filled])
                try await file.write(buffer, at: offset)
                return filled
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }

        // Keep the executable bit, as `scp -p` would.
        let executable = (attributes[.posixPermissions] as? NSNumber).map { $0.intValue & 0o111 != 0 } ?? false
        try? await setPermissions(remotePath, mode: executable ? 0o755 : 0o644)
        try meter.finish()
    }

    // MARK: - Internals

    /// Runs `body` for every chunk of the file with several chunks in flight.
    /// Stops with the first error, cancelling the other chunks.
    private static func pipelined(
        total: Int64?, meter: TransferMeter,
        _ body: @escaping @Sendable (UInt64, UInt32) async throws -> Int
    ) async throws {
        let chunk = UInt64(chunkSize)
        let chunkCount: Int
        if let total {
            chunkCount = total == 0 ? 0 : Int((UInt64(total) + chunk - 1) / chunk)
        } else {
            chunkCount = Int.max // Unknown size: read until the server returns nothing.
        }
        let workers = min(requestsInFlight, max(chunkCount, 1))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0 ..< workers {
                group.addTask {
                    var index = worker
                    while index < chunkCount {
                        try Task.checkCancellation()
                        if meter.isCancelled { throw TransferCancelled() }
                        let offset = chunk * UInt64(index)
                        let length = total.map { UInt32(min(UInt64($0) - offset, UInt64(chunkSize))) } ?? chunkSize
                        let count = try await body(offset, length)
                        guard count > 0 else { break }
                        try meter.add(Int64(count))
                        index += workers
                    }
                }
            }
            do {
                while try await group.next() != nil {}
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// `pwrite` until every byte is on disk.
    private static func writeFully(fd: Int32, bytes: UnsafeRawBufferPointer, at offset: off_t) throws {
        var written = 0
        while written < bytes.count {
            let n = bytes.withMemoryRebound(to: UInt8.self) { raw in
                pwrite(fd, raw.baseAddress!.advanced(by: written), bytes.count - written, offset + off_t(written))
            }
            if n < 0 { throw FileTransferError("Could not write the local file") }
            written += n
        }
    }

    private static func entry(for component: SFTPPathComponent, in directory: String) -> RemoteFileEntry {
        let attributes = component.attributes
        let permissions = attributes.permissions ?? 0
        let type = permissions & 0o170000
        let isDirectory = (attributes.flags.contains(.permissions) && type == 0o040000)
            || (type == 0 && component.longname.hasPrefix("d"))
        let isLink = attributes.flags.contains(.permissions) && type == 0o120000
        return RemoteFileEntry(
            name: component.filename,
            path: joiningPaths(directory, component.filename),
            isDirectory: isDirectory,
            isSymbolicLink: isLink,
            size: attributes.size ?? 0,
            permissions: permissions & 0o7777,
            modified: attributes.accessModificationTime?.modificationTime,
            owner: attributes.uidgid.map { String($0.userId) },
            group: attributes.uidgid.map { String($0.groupId) }
        )
    }

    private func currentClient() throws -> SFTPClient {
        guard let sftp = current else { throw FileTransferError("SFTP is not connected") }
        return sftp
    }

    private func withClient<T: Sendable>(_ body: @escaping @Sendable (SFTPClient) async throws -> T) async throws -> T {
        do {
            return try await body(currentClient())
        } catch {
            throw Self.map(error)
        }
    }

    /// A refusal sent by the server for one file operation, in plain words. The connection
    /// itself is fine, so it must not be reported as a failed connection.
    private static func refusal(in text: String) -> String? {
        let lowered = text.lowercased()
        if lowered.contains("ssh_fx_no_such_file") { return "It is no longer on the server" }
        if lowered.contains("ssh_fx_permission_denied") { return "No permission. The item may belong to another user." }
        if lowered.contains("ssh_fx_op_unsupported") { return "The server does not support this operation" }
        if lowered.contains("ssh_fx_eof") { return "The file on the server is shorter than expected" }
        if lowered.contains("ssh_fx_failure") { return "The server refused the operation and gave no reason" }
        return nil
    }

    private static func map(_ error: Error) -> FileTransferError {
        if let error = error as? FileTransferError { return error }
        if let plain = refusal(in: String(describing: error)) { return FileTransferError(plain) }
        return FileTransferError(SSHError.from(error).message)
    }
}

/// Tracks bytes moved and turns that into throttled progress callbacks.
final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var lastReport = Date.distantPast
    private var cancelled = false
    private let total: Int64?
    private let progress: TransferProgress

    init(total: Int64?, progress: @escaping TransferProgress) {
        self.total = total
        self.progress = progress
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    var transferred: Int64 {
        lock.lock(); defer { lock.unlock() }
        return bytes
    }

    func add(_ count: Int64) throws {
        lock.lock()
        bytes += count
        let due = Date().timeIntervalSince(lastReport) > 0.2
        if due { lastReport = Date() }
        let snapshot = bytes
        lock.unlock()
        guard due else { return }
        if !progress(snapshot, total) {
            lock.lock(); cancelled = true; lock.unlock()
            throw TransferCancelled()
        }
    }

    func finish() throws {
        lock.lock(); let snapshot = bytes; lock.unlock()
        if !progress(snapshot, total) {
            lock.lock(); cancelled = true; lock.unlock()
            throw TransferCancelled()
        }
    }
}

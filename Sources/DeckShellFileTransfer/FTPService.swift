import CCurl
import DeckShellCore
import Foundation

/// `FileTransferProtocol` for FTP and FTPS, on top of the libcurl that ships with macOS.
///
/// libcurl's easy interface is blocking, so every call hops to a private dispatch queue
/// and comes back as `async`. Directory metadata is read with `MLSD` (RFC 3659) and
/// falls back to parsing `LIST` output for servers without it. `chmod` uses `SITE CHMOD`,
/// which most Unix FTP servers support and Windows ones do not.
public final class FTPService: FileTransferProtocol, @unchecked Sendable {
    public let protocolName: String

    private let host: String
    private let port: Int
    private let username: String
    private let password: String
    private let security: FTPSecurityMode
    private let verifyCertificates: Bool

    /// One queue for short control operations, one for long running transfers, so a big
    /// upload never delays a directory listing.
    private let controlQueue = DispatchQueue(label: "com.deckshell.ftp.control", qos: .userInitiated)
    private let transferQueue = DispatchQueue(label: "com.deckshell.ftp.transfer", qos: .userInitiated, attributes: .concurrent)

    private let lock = NSLock()
    private var home = "/"

    private static let globalInit: Void = { _ = deck_curl_global_init() }()

    public init(host: HostConfig, password: String, verifyCertificates: Bool) {
        protocolName = host.ftpSecurity == .plain ? "FTP" : "FTPS"
        self.host = host.address
        port = host.port
        username = host.username
        self.password = password
        security = host.ftpSecurity
        self.verifyCertificates = verifyCertificates
    }

    // MARK: - FileTransferProtocol

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connectedFlag
    }

    private var connectedFlag = false

    public func connect() async throws {
        try await onControl { handle in
            self.configure(handle, url: self.baseURL)
            let quote = QuoteList(["PWD"])
            deck_curl_setopt_pointer(handle, CURLOPT_QUOTE, UnsafeMutableRawPointer(quote.pointer!))
            let box = CallbackBox()
            box.headerSink = { box.collectedHeader += $0 }
            self.installCallbacks(handle, box: box)
            try Self.check(deck_curl_perform(handle), handle)
            if let directory = Self.directory(fromPWD: box.collectedHeader) {
                self.lock.lock(); self.home = directory; self.lock.unlock()
            }
            self.lock.lock(); self.connectedFlag = true; self.lock.unlock()
        }
    }

    public func disconnect() async {
        lock.lock(); connectedFlag = false; lock.unlock()
    }

    public func homeDirectory() async throws -> String {
        lock.lock(); defer { lock.unlock() }
        return home
    }

    /// FTP servers cannot resolve `..` for us, so this is purely lexical.
    public func canonicalPath(_ path: String) async throws -> String {
        var absolute = path
        if !absolute.hasPrefix("/") {
            lock.lock(); let base = home; lock.unlock()
            absolute = base.hasSuffix("/") ? base + absolute : base + "/" + absolute
        }
        var parts: [String] = []
        for component in absolute.split(separator: "/") {
            switch component {
            case ".", "": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(component))
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    public func listDirectory(_ path: String) async throws -> [RemoteFileEntry] {
        let directory = try await canonicalPath(path)
        let listing: Listing = try await onControl { handle in
            try self.fetchListing(handle, directory: directory)
        }

        switch listing {
        case .machineReadable(let text):
            return (Self.parse(MLSD: text, in: directory) ?? []).sorted(by: Self.order)
        case .legacy(let text):
            return Self.parse(LIST: text, directory: directory).sorted(by: Self.order)
        }
    }

    /// Lists `directory`, preferring the machine readable `MLSD` over `LIST`.
    private func fetchListing(_ handle: UnsafeMutableRawPointer, directory: String) throws -> Listing {
        self.configure(handle, url: self.directoryURL(directory))
        let modern = CallbackBox()
        modern.sink = { bytes in modern.text += String(decoding: bytes, as: UTF8.self); return true }
        self.installCallbacks(handle, box: modern)
        deck_curl_setopt_string(handle, CURLOPT_CUSTOMREQUEST, "MLSD")
        if deck_curl_perform(handle) == CURLE_OK, Self.parse(MLSD: modern.text, in: directory) != nil {
            return .machineReadable(modern.text)
        }
        let legacy = CallbackBox()
        legacy.sink = { bytes in legacy.text += String(decoding: bytes, as: UTF8.self); return true }
        self.installCallbacks(handle, box: legacy)
        deck_curl_setopt_string(handle, CURLOPT_CUSTOMREQUEST, "LIST -a")
        var code = deck_curl_perform(handle)
        if code != CURLE_OK {
            // Some servers reject the "-a" argument; plain LIST still shows dotfiles on most.
            let plain = CallbackBox()
            plain.sink = { bytes in plain.text += String(decoding: bytes, as: UTF8.self); return true }
            self.installCallbacks(handle, box: plain)
            deck_curl_setopt_string(handle, CURLOPT_CUSTOMREQUEST, "LIST")
            code = deck_curl_perform(handle)
            try Self.check(code, handle)
            return .legacy(plain.text)
        }
        return .legacy(legacy.text)
    }

    public func createDirectory(_ path: String) async throws {
        try await quote(["MKD \(path)"])
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        try await quote(["RNFR \(oldPath)", "RNTO \(newPath)"])
    }

    public func delete(_ entry: RemoteFileEntry) async -> [DeleteFailure] {
        do {
            if entry.isDirectory {
                let children = try await listDirectory(entry.path)
                var left: [DeleteFailure] = []
                for child in children {
                    left += await delete(child)
                }
                // The folder is reported through what is still inside it.
                guard left.isEmpty else { return left }
                try await quote(["RMD \(entry.path)"])
            } else {
                try await quote(["DELE \(entry.path)"])
            }
        } catch {
            var message = (error as? FileTransferError)?.message ?? error.localizedDescription
            // curl does not say why the server refused a delete command.
            if message.hasPrefix("The server does not support this operation") {
                message = "The server refused to delete it. It may belong to another user, or the folder may not be empty."
            }
            return [DeleteFailure(entry: entry, reason: DeleteFailure.reason(forMessage: message))]
        }
        return []
    }

    public func setPermissions(_ path: String, mode: UInt32) async throws {
        try await quote(["SITE CHMOD \(String(mode, radix: 8)) \(path)"])
    }

    public func download(remotePath: String, to localURL: URL, progress: @escaping TransferProgress) async throws {
        try? FileManager.default.removeItem(at: localURL)
        guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
            throw FileTransferError("Could not create the local file: \(localURL.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }
        try await onTransfer { curl -> Void in
            self.configure(curl, url: self.fileURL(remotePath))
            let box = CallbackBox()
            box.progress = progress
            box.sink = { text in
                do { try handle.write(contentsOf: text) } catch { return false }
                return true
            }
            self.installCallbacks(curl, box: box)
            try Self.check(deck_curl_perform(curl), curl)
        }
    }

    public func upload(localURL: URL, to remotePath: String, progress: @escaping TransferProgress) async throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        let reader = ChunkReader(handle: handle, chunkSize: 1 << 20)

        try await onTransfer { curl -> Void in
            self.configure(curl, url: self.fileURL(remotePath))
            let box = CallbackBox()
            box.progress = progress
            box.readSource = { want in reader.next(upTo: want) ?? [] }
            self.installCallbacks(curl, box: box)
            deck_curl_setopt_long(curl, CURLOPT_UPLOAD, Int(1))
            deck_curl_setopt_offset(curl, CURLOPT_INFILESIZE_LARGE, curl_off_t(size))
            try Self.check(deck_curl_perform(curl), curl)
        }
    }

    // MARK: - libcurl plumbing

    private enum Listing: Sendable {
        case machineReadable(String)
        case legacy(String)
    }

    private var scheme: String { security == .implicitTLS ? "ftps" : "ftp" }
    private var needsTLS: Bool { security != .plain }

    /// `ftp://host:port/` with the host in brackets when it is an IPv6 literal.
    private var baseURL: String {
        let authority = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(authority):\(port)/"
    }

    /// libcurl encodes the path for us and handles non-ASCII names.
    private func url(path: String, isDirectory: Bool) -> String {
        guard let parts = curl_url() else { return baseURL + path }
        defer { curl_url_cleanup(parts) }
        curl_url_set(parts, CURLUPART_URL, baseURL, 0)
        curl_url_set(parts, CURLUPART_PATH, path, UInt32(CURLU_URLENCODE))
        var raw: UnsafeMutablePointer<CChar>?
        curl_url_get(parts, CURLUPART_URL, &raw, 0)
        guard let raw else { return baseURL + path }
        defer { curl_free(raw) }
        var text = String(cString: raw)
        if isDirectory, !text.hasSuffix("/") { text += "/" }
        return text
    }

    private func directoryURL(_ path: String) -> String { url(path: path, isDirectory: true) }
    private func fileURL(_ path: String) -> String { url(path: path, isDirectory: false) }

    private func configure(_ curl: UnsafeMutableRawPointer, url: String) {
        deck_curl_setopt_string(curl, CURLOPT_URL, url)
        deck_curl_setopt_string(curl, CURLOPT_USERNAME, username)
        deck_curl_setopt_string(curl, CURLOPT_PASSWORD, password)
        deck_curl_setopt_long(curl, CURLOPT_CONNECTTIMEOUT, Int(Int32(15)))
        deck_curl_setopt_long(curl, CURLOPT_SERVER_RESPONSE_TIMEOUT, Int(Int32(30)))
        // Abort when less than 1 byte/s is moved for a minute.
        deck_curl_setopt_long(curl, CURLOPT_LOW_SPEED_LIMIT, Int(Int32(1)))
        deck_curl_setopt_long(curl, CURLOPT_LOW_SPEED_TIME, Int(Int32(60)))
        deck_curl_setopt_long(curl, CURLOPT_NOSIGNAL, Int(1))
        deck_curl_setopt_long(curl, CURLOPT_TCP_KEEPALIVE, Int(1))
        deck_curl_setopt_long(curl, CURLOPT_FTP_SKIP_PASV_IP, Int(1))
        deck_curl_setopt_long(curl, CURLOPT_FTP_USE_EPSV, Int(1))
        deck_curl_setopt_long(curl, CURLOPT_ACCEPTTIMEOUT_MS, Int(30_000))
        if needsTLS {
            deck_curl_setopt_long(curl, CURLOPT_USE_SSL, Int(CURLUSESSL_ALL.rawValue))
            deck_curl_setopt_long(curl, CURLOPT_SSL_VERIFYPEER, Int(verifyCertificates ? 1 : 0))
            deck_curl_setopt_long(curl, CURLOPT_SSL_VERIFYHOST, Int(verifyCertificates ? 2 : 0))
        }
        _ = Self.globalInit
    }

    /// `CURLoption` is imported as its raw integer; keep the call sites readable.
    private static func option(_ value: CURLoption) -> Int { Int(value.rawValue) }

    private func installCallbacks(_ curl: UnsafeMutableRawPointer, box: CallbackBox) {
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        deck_curl_setopt_long(curl, CURLOPT_NOPROGRESS, Int(0))
        deck_curl_setopt_progress(curl, CURLOPT_XFERINFOFUNCTION, Self.progressCallback)
        deck_curl_setopt_pointer(curl, CURLOPT_XFERINFODATA, pointer)
        deck_curl_setopt_write(curl, CURLOPT_WRITEFUNCTION, Self.writeCallback)
        deck_curl_setopt_pointer(curl, CURLOPT_WRITEDATA, pointer)
        deck_curl_setopt_read(curl, CURLOPT_READFUNCTION, Self.readCallback)
        deck_curl_setopt_pointer(curl, CURLOPT_READDATA, pointer)
        deck_curl_setopt_write(curl, CURLOPT_HEADERFUNCTION, Self.headerCallback)
        deck_curl_setopt_pointer(curl, CURLOPT_HEADERDATA, pointer)
        deck_curl_setopt_pointer(curl, CURLOPT_ERRORBUFFER, UnsafeMutableRawPointer(box.errorBuffer))
    }

    /// Runs a short request on the control queue.
    private func onControl<T: Sendable>(_ body: @escaping @Sendable (UnsafeMutableRawPointer) throws -> T) async throws -> T {
        try await perform(on: controlQueue, body)
    }

    private func onTransfer<T: Sendable>(_ body: @escaping @Sendable (UnsafeMutableRawPointer) throws -> T) async throws -> T {
        try await perform(on: transferQueue, body)
    }

    private func perform<T: Sendable>(on queue: DispatchQueue, _ body: @escaping @Sendable (UnsafeMutableRawPointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async(execute: {
                guard let handle = curl_easy_init() else {
                    continuation.resume(throwing: FileTransferError("Could not start the FTP client"))
                    return
                }
                let curl = UnsafeMutableRawPointer(handle)
                defer { curl_easy_cleanup(curl) }
                do {
                    let value = try body(curl)
                    continuation.resume(returning: value)
                } catch {
                    continuation.resume(throwing: error)
                }
            })
        }
    }

    /// Runs FTP commands that must all succeed (each answer below 400).
    private func quote(_ commands: [String]) async throws {
        try await onControl { curl -> Void in
            self.configure(curl, url: self.baseURL)
            let box = CallbackBox()
            self.installCallbacks(curl, box: box)
            deck_curl_setopt_long(curl, CURLOPT_NOBODY, Int(1))
            deck_curl_setopt_long(curl, CURLOPT_HEADER, Int(1))
            let list = QuoteList(commands)
            deck_curl_setopt_pointer(curl, CURLOPT_QUOTE, UnsafeMutableRawPointer(list.pointer!))
            try Self.check(deck_curl_perform(curl), curl)
        }
    }

    private static func check(_ code: CURLcode, _ curl: UnsafeMutableRawPointer) throws {
        guard code != CURLE_OK else { return }
        if code == CURLE_ABORTED_BY_CALLBACK { throw TransferCancelled() }
        throw FileTransferError(describe(code, curl))
    }

    /// Turns a libcurl status into something a person can act on.
    private static func describe(_ code: CURLcode, _ curl: UnsafeMutableRawPointer) -> String {
        let detail = String(cString: deck_curl_strerror(code))
        switch code {
        case CURLE_COULDNT_RESOLVE_HOST: return "Could not resolve the server name. Check the address."
        case CURLE_COULDNT_CONNECT: return "Connection failed. Check the address and port, and that the FTP service is running."
        case CURLE_OPERATION_TIMEDOUT: return "Connection timed out. Check the network or firewall (FTP needs its data ports open)."
        case CURLE_REMOTE_ACCESS_DENIED: return "Login was refused or permission is missing. Check the user name, password and folder permissions."
        case CURLE_UPLOAD_FAILED: return "Upload failed: the server refused the write"
        case CURLE_REMOTE_FILE_NOT_FOUND: return "The remote file does not exist"
        case CURLE_QUOTE_ERROR: return "The server does not support this operation (SITE CHMOD may be disabled), or the path does not exist"
        case CURLE_PEER_FAILED_VERIFICATION: return "The TLS certificate could not be verified. Turn off “Verify FTPS / TLS certificates” in Settings to connect anyway."
        case CURLE_FTP_WEIRD_PASS_REPLY, CURLE_FTP_WEIRD_PASV_REPLY: return "The server sent an unexpected FTP response"
        case CURLE_USE_SSL_FAILED: return "The server does not support FTPS. Use plain FTP instead."
        case CURLE_SSL_CONNECT_ERROR: return "The TLS handshake failed. Check the FTPS mode (explicit or implicit) and the port."
        default: return "FTP operation failed (\(detail))"
        }
    }

    // MARK: - Callbacks (no captures: they read everything through the box pointer)

    private static let writeCallback: curl_write_callback = { data, size, count, userdata in
        guard let data else { return 0 }
        let length = size * count
        guard let box = FTPService.box(userdata) else { return length }
        return box.sink(Array(UnsafeRawBufferPointer(start: data, count: length))) ? length : 0
    }

    private static let headerCallback: curl_write_callback = { data, size, count, userdata in
        guard let data else { return 0 }
        let length = size * count
        guard let box = FTPService.box(userdata) else { return length }
        box.headerSink(String(decoding: UnsafeRawBufferPointer(start: data, count: length), as: UTF8.self))
        return length
    }

    private static let readCallback: curl_read_callback = { buffer, size, count, userdata in
        guard let buffer else { return 0 }
        let length = size * count
        guard let box = FTPService.box(userdata), let chunk = box.readSource?(length), !chunk.isEmpty else { return 0 }
        chunk.withUnsafeBytes { raw in
            _ = memcpy(buffer, raw.baseAddress, min(raw.count, length))
        }
        return min(chunk.count, length)
    }

    private static let progressCallback: curl_xferinfo_callback = { userdata, downloadTotal, downloadNow, uploadTotal, uploadNow in
        guard let box = FTPService.box(userdata), let progress = box.progress else { return 0 }
        let total = uploadTotal > 0 ? uploadTotal : downloadTotal
        let now = uploadTotal > 0 ? uploadNow : downloadNow
        return progress(Int64(now), total > 0 ? Int64(total) : nil) ? 0 : 1
    }

    private static func box(_ pointer: UnsafeMutableRawPointer?) -> CallbackBox? {
        pointer.map { Unmanaged<CallbackBox>.fromOpaque($0).takeUnretainedValue() }
    }

    // MARK: - Listing parsers

    /// `257 "/home/user" is current directory` -> `/home/user`
    private static func directory(fromPWD response: String) -> String? {
        for line in response.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("257") else { continue }
            if let first = line.firstIndex(of: "\""), let last = line.lastIndex(of: "\""), first < last {
                return String(line[line.index(after: first) ..< last])
            }
        }
        return nil
    }

    private static func order(_ lhs: RemoteFileEntry, _ rhs: RemoteFileEntry) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    /// Returns `nil` when the text is not an MLSD listing (so the caller can fall back).
    static func parse(MLSD text: String, in directory: String) -> [RemoteFileEntry]? {
        var entries: [RemoteFileEntry] = []
        var sawFacts = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: " ") else { continue }
            let factsText = line[..<separator]
            let name = String(line[line.index(after: separator)...])
            guard !name.isEmpty, factsText.contains("=") else { continue }
            sawFacts = true

            var facts: [String: String] = [:]
            for fact in factsText.split(separator: ";") {
                if let equals = fact.firstIndex(of: "=") {
                    facts[String(fact[..<equals]).lowercased()] = String(fact[fact.index(after: equals)...])
                }
            }
            let type = (facts["type"] ?? "").lowercased()
            if type == "cdir" || type == "pdir" { continue }
            let isLink = type.contains("slink")
            let isDirectory = type == "dir"
            entries.append(RemoteFileEntry(
                name: name,
                path: joiningPaths(directory, name),
                isDirectory: isDirectory,
                isSymbolicLink: isLink,
                size: UInt64(facts["size"] ?? "") ?? 0,
                permissions: facts["unix.mode"].flatMap { UInt32($0, radix: 8) } ?? (isDirectory || isLink ? 0o755 : 0o644),
                modified: facts["modify"].flatMap(parseModify),
                owner: facts["unix.owner"],
                group: facts["unix.group"]
            ))
        }
        return sawFacts ? entries : nil
    }

    /// Classic `ls -l` and Windows `dir` output, best effort.
    static func parse(LIST text: String, directory: String) -> [RemoteFileEntry] {
        var entries: [RemoteFileEntry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 8 else { continue }
            let first = fields[0]

            if first.count >= 10, ["-", "d", "l"].contains(first.first!), let name = nameRange(afterField: 7, in: line) {
                // -rw-r--r--  1 user group 4096 Jan 12 2025 name with spaces
                let date = unixDate(month: String(fields[5]), day: String(fields[6]), tail: String(fields[7]))
                var entryName = name
                if first.first == "l", let arrow = entryName.range(of: " -> ") {
                    entryName = String(entryName[..<arrow.lowerBound])
                }
                entries.append(RemoteFileEntry(
                    name: entryName, path: joiningPaths(directory, entryName),
                    isDirectory: first.first == "d", isSymbolicLink: first.first == "l",
                    size: UInt64(fields[4]) ?? 0, permissions: posixMode(from: String(first)),
                    modified: date, owner: String(fields[2]), group: String(fields[3])
                ))
            } else if first.count == 8, first.dropFirst(2).first == "-", fields[1].hasSuffix("M") {
                // 01-12-25  10:11AM       <DIR>          name
                let date = dosDate(date: String(fields[0]), time: String(fields[1]))
                let isDirectory = fields[2] == "<DIR>"
                let size = isDirectory ? 0 : (UInt64(fields[2]) ?? 0)
                guard let nameRange = nameRange(afterField: 3, in: line) else { continue }
                entries.append(RemoteFileEntry(
                    name: nameRange, path: joiningPaths(directory, nameRange),
                    isDirectory: isDirectory, size: size, permissions: isDirectory ? 0o755 : 0o644, modified: date
                ))
            }
        }
        return entries
    }

    private static func number(_ text: String?) -> UInt64 {
        UInt64(text ?? "") ?? 0
    }

    /// Text after the first `count` whitespace separated fields.
    private static func nameRange(afterField count: Int, in line: Substring) -> String? {
        var index = line.startIndex
        var seen = 0
        while seen < count, let space = line[index...].firstIndex(of: " ") {
            index = space
            while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
            seen += 1
        }
        guard seen == count, index < line.endIndex else { return nil }
        return String(line[index...])
    }

    private static func posixMode(from text: String) -> UInt32 {
        let bits: [(Character, UInt32)] = [("r", 0o400), ("w", 0o200), ("x", 0o100)]
        var mode: UInt32 = 0
        let chars = Array(text.dropFirst())
        for group in 0 ..< 3 {
            for (position, bit) in bits.enumerated() {
                if chars[group * 3 + position] == bit.0 { mode |= bit.1 >> (group * 3) }
            }
        }
        return mode
    }

    private static let monthNumbers: [String: Int] = ["Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
                                                      "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12]
    private static func unixDate(month: String, day: String, tail: String) -> Date? {
        var components = DateComponents()
        components.month = monthNumbers[month]
        components.day = Int(day)
        if tail.contains(":") {
            components.year = Calendar.current.component(.year, from: Date())
            components.hour = Int(tail.prefix(2))
            components.minute = Int(tail.suffix(2))
        } else {
            components.year = Int(tail)
        }
        return Calendar.current.date(from: components)
    }

    private static func dosDate(date: String, time: String) -> Date? {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.month = parts[0]
        components.day = parts[1]
        components.year = parts[2] < 100 ? 2000 + parts[2] : parts[2]
        let isPM = time.uppercased().hasSuffix("PM")
        let digits = time.filter(\.isNumber)
        components.hour = Int(digits.prefix(2)).map { ($0 % 12) + (isPM ? 12 : 0) }
        components.minute = Int(digits.suffix(2))
        return Calendar.current.date(from: components)
    }

    /// `YYYYMMDDHHMMSS` from MLSD, as UTC.
    private static func parseModify(_ text: String) -> Date? {
        let digits = text.filter(\.isNumber)
        guard digits.count >= 14, let value = Int(digits) else { return nil }
        var components = DateComponents()
        components.year = value / 10_000_000_000
        components.month = (value / 100_000_000) % 100
        components.day = (value / 1_000_000) % 100
        components.hour = (value / 10_000) % 100
        components.minute = (value / 100) % 100
        components.second = value % 100
        return Calendar(identifier: .gregorian).date(from: components)
    }
}

/// Everything the C callbacks need, reachable through one pointer.
private final class CallbackBox: @unchecked Sendable {
    var sink: ([UInt8]) -> Bool = { _ in true }
    var headerSink: (String) -> Void = { _ in }
    var readSource: ((Int) -> [UInt8])?
    var progress: TransferProgress?
    var text = ""
    var collectedHeader = ""
    /// libcurl writes the human readable error here.
    let errorBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: 256)

    init() { errorBuffer.initialize(repeating: 0, count: 256) }
    deinit { errorBuffer.deallocate() }
}

/// Hands libcurl the next chunk of a local file, in order.
private final class ChunkReader: @unchecked Sendable {
    private let handle: FileHandle
    private let chunkSize: Int
    private var buffer = Data()
    private var exhausted = false
    private let lock = NSLock()

    init(handle: FileHandle, chunkSize: Int) {
        self.handle = handle
        self.chunkSize = chunkSize
    }

    func next(upTo want: Int) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        if buffer.isEmpty {
            if exhausted { return nil }
            buffer = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if buffer.isEmpty { exhausted = true; return nil }
        }
        let count = min(want, buffer.count)
        let chunk = buffer.prefix(count)
        buffer.removeFirst(count)
        return [UInt8](chunk)
    }
}

/// libcurl's `curl_slist` for `CURLOPT_QUOTE`; every command must succeed or the transfer aborts.
private final class QuoteList {
    private var list: UnsafeMutablePointer<curl_slist>?

    init(_ commands: [String]) {
        for command in commands {
            list = curl_slist_append(list, command)
        }
    }

    var pointer: UnsafeMutablePointer<curl_slist>? { list }

    deinit {
        if let list { curl_slist_free_all(list) }
    }
}

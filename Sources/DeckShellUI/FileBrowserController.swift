import AppKit
import Combine
import DeckShellCore
import DeckShellFileTransfer
import DeckShellSSH
import Foundation
import UniformTypeIdentifiers

enum OverwriteChoice { case overwrite, skip }

/// What to do with files that exist on the server already, for one upload.
private final class OverwritePolicy {
    /// Set once "apply to all" was ticked.
    var choice: OverwriteChoice?
    /// Remote folders listed already, with the file names and folder names in them.
    var listed: [String: (files: Set<String>, folders: Set<String>)] = [:]
}

/// What a delete left behind.
struct DeleteReport: Identifiable {
    let id = UUID()
    let failures: [DeleteFailure]
}

/// Drives one SFTP / FTP tab: navigation, selection, file operations and the transfer queue.
@MainActor
final class FileBrowserController: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case ready
        case failed(String)
    }

    enum SortField: String, CaseIterable, Identifiable {
        case name, size, modified
        var id: String { rawValue }
    }

    let host: HostConfig
    let queue = TransferQueue()

    @Published private(set) var state: State = .idle
    @Published private(set) var path = ""
    @Published private(set) var entries: [RemoteFileEntry] = []
    @Published private(set) var selection: Set<String> = []
    /// The row the last plain or Command-click landed on; a Shift-click starts from here.
    private var selectionAnchor: String?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published var showHidden: Bool
    @Published var sortBy: SortField = .name
    @Published var sortAscending = true
    @Published var queueExpanded = true
    /// Shown as a banner above the file list until dismissed.
    @Published var error: String?
    /// A delete in progress; the list waits for it.
    @Published private(set) var isDeleting = false
    /// Set when a delete leaves items behind; the view shows it as a sheet.
    @Published var deleteReport: DeleteReport?

    private let password: String?
    private let passphrase: String?
    private let hostKeyPrompt: HostKeyPrompt
    private let verifyCertificates: Bool
    private var service: FileTransferProtocol?
    private var connection: SSHConnection?
    /// Set when the browser belongs to an SSH tab that is already logged in.
    private var sharedConnection: SSHConnection?
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    private var listingGeneration = 0
    private var refreshWork: DispatchWorkItem?

    init(host: HostConfig, password: String?, passphrase: String?, hostKeyPrompt: HostKeyPrompt, settings: AppSettings) {
        self.host = host
        self.password = password
        self.passphrase = passphrase
        self.hostKeyPrompt = hostKeyPrompt
        verifyCertificates = settings.verifyCertificates
        showHidden = settings.showHiddenFiles
        queue.maxConcurrent = settings.maxConcurrentTransfers
        queue.onSettled = { [weak self] task in
            // Uploads change the listing; downloads do not.
            // A file that failed is shown in its job's line, so there is no alert for each one.
            if task.direction == .upload { self?.refreshDebounced() }
        }
    }

    var visibleEntries: [RemoteFileEntry] {
        var list = entries.filter { showHidden || !$0.isHidden }
        let ascending = sortAscending
        list.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            var result: Bool
            switch sortBy {
            case .name: result = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .size: result = lhs.size < rhs.size
            case .modified: result = (lhs.modified ?? .distantPast) < (rhs.modified ?? .distantPast)
            }
            return ascending ? result : !result
        }
        return list
    }

    var selectedEntries: [RemoteFileEntry] {
        entries.filter { selection.contains($0.path) }
    }

    // MARK: - Connection

    func start() {
        guard state == .idle else { return }
        state = .connecting
        let host = self.host
        let password = self.password
        let passphrase = self.passphrase
        let prompt = self.hostKeyPrompt
        let verify = self.verifyCertificates

        Task { [weak self] in
            do {
                let service: FileTransferProtocol
                var connection: SSHConnection?
                switch host.protocolType {
                case .ssh, .sftp:
                    let ssh: SSHConnection
                    if let sharedConnection {
                        ssh = sharedConnection
                    } else {
                        ssh = try await SSHConnection.connect(host: host, password: password, passphrase: passphrase, hostKeyDelegate: prompt)
                    }
                    connection = ssh
                    let sftp = SFTPService(connection: ssh)
                    try await sftp.connect()
                    service = sftp
                default:
                    let ftp = FTPService(host: host, password: password ?? "", verifyCertificates: verify)
                    try await ftp.connect()
                    service = ftp
                }
                guard let self else { await service.disconnect(); return }
                self.service = service
                self.connection = connection
                let start = host.remotePath.isEmpty ? (try await service.homeDirectory()) : host.remotePath
                self.state = .ready
                await self.navigate(to: start, record: true)
            } catch {
                let message = (error as? SSHError)?.message ?? (error as? FileTransferError)?.message ?? error.localizedDescription
                self?.state = .failed(message)
            }
        }
    }

    /// Starts inside an SSH tab: SFTP runs over the tab's connection instead of a new login.
    func start(over connection: SSHConnection) {
        sharedConnection = connection
        start()
    }

    func disconnect() async {
        refreshWork?.cancel()
        queue.cancelAll()
        await service?.disconnect()
        // A shared connection belongs to the tab and stays open for the terminal.
        if sharedConnection == nil { await connection?.close() }
        service = nil
        connection = nil
    }

    // MARK: - Navigation

    func navigate(to newPath: String, record: Bool = true) async {
        guard let service, !newPath.isEmpty else { return }
        if record, newPath != path {
            backStack.append(path)
            forwardStack.removeAll()
        }
        path = newPath
        selection.removeAll()
        updateHistoryFlags()
        await reload()
    }

    func open(_ entry: RemoteFileEntry) {
        guard entry.isDirectory else {
            download(entries: [entry], to: nil)
            return
        }
        Task { await navigate(to: entry.path) }
    }

    func goUp() {
        guard let parent = parentPath(of: path) else { return }
        Task { await navigate(to: parent) }
    }

    func goHome() {
        Task {
            guard let home = try? await service?.homeDirectory() else { return }
            await navigate(to: home)
        }
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(path)
        Task { await navigate(to: previous, record: false) }
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(path)
        Task { await navigate(to: next, record: false) }
    }

    func refresh() async {
        await reload()
    }

    private func refreshDebounced() {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { await self?.reload() } }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func updateHistoryFlags() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }

    /// Lists the current directory; a later request always wins over an earlier one.
    // MARK: - Folder chooser

    /// The home directory on the server, or `nil` while it is unknown.
    var remoteHome: String? {
        get async { try? await service?.homeDirectory() }
    }

    /// The folders directly inside a remote directory.
    func folders(in path: String) async throws -> [RemoteFileEntry] {
        guard let service else { throw FileTransferError("Not connected") }
        return try await service.listDirectory(path)
            .filter(\.isDirectory)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func reload() async {
        guard let service else { return }
        listingGeneration += 1
        let generation = listingGeneration
        do {
            let listed = try await service.listDirectory(path)
            guard generation == listingGeneration else { return }
            entries = listed
            error = nil
        } catch {
            guard generation == listingGeneration else { return }
            entries = []
            self.error = (error as? FileTransferError)?.message ?? error.localizedDescription
        }
    }

    // MARK: - Selection

    func toggleSelection(_ entry: RemoteFileEntry) {
        if selection.contains(entry.path) { selection.remove(entry.path) } else { selection.insert(entry.path) }
        selectionAnchor = entry.path
    }

    func selectOnly(_ entry: RemoteFileEntry) {
        selection = [entry.path]
        selectionAnchor = entry.path
    }

    /// Shift-click: every row from the one clicked last to this one, in the order shown.
    func selectThrough(_ entry: RemoteFileEntry) {
        let paths = visibleEntries.map(\.path)
        if let anchor = selectionAnchor, let from = paths.firstIndex(of: anchor), let to = paths.firstIndex(of: entry.path) {
            selection = Set(paths[min(from, to)...max(from, to)])
        } else {
            selectOnly(entry)
        }
    }

    func select(paths: Set<String>) {
        selection = paths
    }

    // MARK: - File operations

    func createDirectory(named name: String) async {
        guard let service, !name.isEmpty else { return }
        do {
            try await service.createDirectory(joiningPaths(path, name))
            await reload()
        } catch {
            self.error = (error as? FileTransferError)?.message ?? error.localizedDescription
        }
    }

    func rename(_ entry: RemoteFileEntry, to newName: String) async {
        guard let service, !newName.isEmpty, newName != entry.name else { return }
        do {
            try await service.rename(from: entry.path, to: joiningPaths(path, newName))
            selection.removeAll()
            await reload()
        } catch {
            self.error = (error as? FileTransferError)?.message ?? error.localizedDescription
        }
    }

    /// Deletes what it can. What the server refuses is reported in `deleteReport` afterwards.
    func delete(_ targets: [RemoteFileEntry]) async {
        guard let service, !targets.isEmpty, !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        var left: [DeleteFailure] = []
        for entry in targets {
            left += await service.delete(entry)
        }
        selection.removeAll()
        await reload()
        if !left.isEmpty { deleteReport = DeleteReport(failures: left) }
    }

    func setPermissions(_ entry: RemoteFileEntry, mode: UInt32) async {
        guard let service else { return }
        do {
            try await service.setPermissions(entry.path, mode: mode)
            await reload()
        } catch {
            self.error = (error as? FileTransferError)?.message ?? error.localizedDescription
        }
    }

    // MARK: - Transfers

    // MARK: - Transfers

    /// Uploads files or folders (dropped from Finder or the local pane) into `directory`,
    /// the current one by default. Everything in the call is one job: one line in the list.
    func upload(_ urls: [URL], to directory: String? = nil) {
        let target = directory ?? path
        let job = queue.makeJob(.upload, named: Self.jobName(for: urls.map(\.lastPathComponent)))
        Task {
            let policy = OverwritePolicy()
            for url in urls { await uploadItem(url, into: target, job: job, policy: policy) }
            job.finishCollecting()
        }
    }

    /// Walks a file or folder. A folder that cannot be made or read is reported on the job
    /// and skipped; the other files still go through.
    private func uploadItem(_ url: URL, into directory: String, job: TransferJob, policy: OverwritePolicy) async {
        guard !job.isCancelled else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            job.note("\(url.lastPathComponent) no longer exists")
            return
        }
        guard let service else {
            job.note("Not connected")
            return
        }
        let remotePath = joiningPaths(directory, url.lastPathComponent)

        if isDirectory.boolValue {
            do {
                try await service.createDirectory(remotePath)
            } catch {
                // A folder that exists already is fine. Anything else means its files would
                // all fail one by one, so the folder is reported once and skipped.
                let exists = (try? await service.listDirectory(remotePath)) != nil
                guard exists else {
                    job.note("Could not create the folder \(url.lastPathComponent)")
                    return
                }
            }
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            } catch {
                job.note("Could not read the local folder \(url.lastPathComponent)")
                return
            }
            for child in children { await uploadItem(child, into: remotePath, job: job, policy: policy) }
        } else {
            // A file or a folder of the same name is skipped unless the user says to overwrite it.
            let name = url.lastPathComponent
            let names = await remoteNames(in: directory, service: service, policy: policy)
            let remoteIsFolder = names.folders.contains(name)
            if remoteIsFolder || names.files.contains(name) {
                guard decideOverwrite(name, in: directory, policy: policy, remote: true, isFolder: remoteIsFolder) else { return }
                if remoteIsFolder {
                    // Overwriting a folder means removing it first, with everything inside it.
                    let left = await service.delete(RemoteFileEntry(name: name, path: remotePath, isDirectory: true))
                    guard left.isEmpty else {
                        job.note("Could not replace the folder \(name)")
                        return
                    }
                }
            }
            queue.enqueue(.upload, fileName: url.lastPathComponent, remotePath: remotePath, localURL: url, job: job) { [weak service] progress in
                guard let service else { throw FileTransferError("Connection closed") }
                try await service.upload(localURL: url, to: remotePath, progress: progress)
            }
        }
    }

    /// The names in a remote folder. Each folder is listed once per upload.
    private func remoteNames(in directory: String, service: FileTransferProtocol, policy: OverwritePolicy) async -> (files: Set<String>, folders: Set<String>) {
        if let known = policy.listed[directory] { return known }
        // A folder that cannot be listed counts as empty, so the upload goes ahead as it used to.
        let entries = (try? await service.listDirectory(directory)) ?? []
        let names = (files: Set(entries.filter { !$0.isDirectory }.map(\.name)),
                     folders: Set(entries.filter(\.isDirectory).map(\.name)))
        policy.listed[directory] = names
        return names
    }

    /// Asks about a file that exists on the server, unless the answer was given for all.
    /// Returns `true` to overwrite it.
    private func decideOverwrite(_ name: String, in directory: String, policy: OverwritePolicy, remote: Bool, isFolder: Bool = false) -> Bool {
        if let choice = policy.choice, !isFolder { return choice == .overwrite }
        let (choice, forAll) = Prompt.overwrite(name: name, in: directory, remote: remote, isFolder: isFolder)
        if forAll { policy.choice = choice }
        return choice == .overwrite
    }

    /// Downloads entries into `directory`, or the Downloads folder when `nil`. Folders are
    /// taken as a whole. Everything in the call is one job.
    func download(entries: [RemoteFileEntry], to directory: URL?) {
        let target = directory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let job = queue.makeJob(.download, named: Self.jobName(for: entries.map(\.name)))
        Task {
            let policy = OverwritePolicy()
            for entry in entries { await downloadEntry(entry, into: target, job: job, policy: policy) }
            job.finishCollecting()
        }
    }

    private func downloadEntry(_ entry: RemoteFileEntry, into directory: URL, job: TransferJob, policy: OverwritePolicy) async {
        guard !job.isCancelled else { return }
        guard let service else {
            job.note("Not connected")
            return
        }
        let localURL = directory.appendingPathComponent(entry.name)

        if entry.isDirectory {
            do {
                try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
            } catch {
                job.note("Could not create the folder \(entry.name)")
                return
            }
            let children: [RemoteFileEntry]
            do {
                children = try await service.listDirectory(entry.path)
            } catch {
                job.note("Could not read the folder \(entry.name)")
                return
            }
            for child in children { await downloadEntry(child, into: localURL, job: job, policy: policy) }
        } else {
            // Something of the same name on this Mac is skipped unless the user says to overwrite it.
            var localIsFolder: ObjCBool = false
            let existsLocally = FileManager.default.fileExists(atPath: localURL.path, isDirectory: &localIsFolder)
            if existsLocally,
               !decideOverwrite(entry.name, in: directory.path, policy: policy, remote: false, isFolder: localIsFolder.boolValue) {
                return
            }
            queue.enqueue(.download, fileName: entry.name, remotePath: entry.path, localURL: localURL,
                          expectedSize: Int64(entry.size), job: job) { [weak service] progress in
                guard let service else { throw FileTransferError("Connection closed") }
                try await service.download(remotePath: entry.path, to: localURL, progress: progress)
            }
        }
    }

    /// A job is named after its single item, or by how many items it has.
    private static func jobName(for names: [String]) -> String {
        if names.count == 1, let only = names.first { return only }
        return "\(max(names.count, 1)) Items"
    }

    /// Lets the user pick a folder, then downloads `entries` into it.
    func downloadToChosenFolder(entries: [RemoteFileEntry]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Download Here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        download(entries: entries, to: url)
    }

    /// The folder shown by the local pane of the SFTP window; "Download" puts files here.
    var localDirectory = FileManager.default.homeDirectoryForCurrentUser

    /// The remote entry being dragged, so the local pane of the SFTP window knows what was
    /// dropped on it.
    private(set) var draggedEntry: RemoteFileEntry?

    /// Provider for dragging a remote file into Finder or onto the local pane.
    func dragProvider(for entry: RemoteFileEntry) -> NSItemProvider {
        draggedEntry = entry
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let service = self.service
        provider.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [.openInPlace], visibility: .all) { [weak self] completion in
            guard let self, let service, !entry.isDirectory else {
                completion(nil, false, FileTransferError("For folders, use “Download To…”"))
                return nil
            }
            // A private scratch folder, so Finder can move the finished file wherever it was dropped.
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("DeckShell-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent(entry.name)
            try? FileManager.default.createDirectory(at: scratch.deletingLastPathComponent(), withIntermediateDirectories: true)
            Task { @MainActor in
                do {
                    try await self.queue.perform(.download, fileName: entry.name, remotePath: entry.path, localURL: scratch,
                                                 expectedSize: Int64(entry.size)) { progress in
                        try await service.download(remotePath: entry.path, to: scratch, progress: progress)
                    }
                    completion(scratch, true, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    func chooseUploadFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }
}

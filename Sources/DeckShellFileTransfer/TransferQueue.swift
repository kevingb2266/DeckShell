import Combine
import Foundation

public enum TransferDirection: Sendable {
    case upload
    case download

    public var symbolName: String {
        switch self {
        case .upload: return "arrow.up.circle.fill"
        case .download: return "arrow.down.circle.fill"
        }
    }

    var verb: String {
        switch self {
        case .upload: return "Upload"
        case .download: return "Download"
        }
    }
}

/// Thread safe flag checked between chunks so a cancelled transfer stops promptly.
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock(); value = true; lock.unlock()
    }
}

/// One upload or download shown in the transfer queue.
@MainActor
public final class TransferTask: ObservableObject, Identifiable {
    public enum State: Equatable {
        case waiting
        case running
        case finished
        case failed(String)
        case cancelled

        public var isTerminal: Bool {
            switch self {
            case .finished, .failed, .cancelled: return true
            case .waiting, .running: return false
            }
        }

        var isFailure: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    public let id = UUID()
    public let direction: TransferDirection
    public let fileName: String
    public let remotePath: String
    public let localURL: URL

    @Published public private(set) var state: State = .waiting
    @Published public private(set) var transferred: Int64 = 0
    @Published public private(set) var total: Int64?
    /// Bytes per second over the last few seconds.
    @Published public private(set) var speed: Double = 0

    private let operation: @Sendable (@escaping TransferProgress) async throws -> Void
    private let cancellation = CancellationFlag()
    private var task: Task<Void, Never>?
    private var samples: [(time: Date, bytes: Int64)] = []
    private let expectedSize: Int64?

    public init(
        direction: TransferDirection, fileName: String, remotePath: String, localURL: URL,
        expectedSize: Int64? = nil,
        operation: @escaping @Sendable (@escaping TransferProgress) async throws -> Void
    ) {
        self.direction = direction
        self.fileName = fileName
        self.remotePath = remotePath
        self.localURL = localURL
        total = expectedSize
        self.expectedSize = expectedSize
        self.operation = operation
    }

    public var progressFraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(transferred) / Double(total))
    }

    public var formattedSpeed: String {
        guard state == .running, speed > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
    }

    public var formattedProgress: String {
        let done = ByteCountFormatter.string(fromByteCount: transferred, countStyle: .file)
        guard let total else { return done }
        return done + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    /// Called by the queue when a slot is free.
    func start(onSettled: @escaping @MainActor (TransferTask) -> Void) {
        guard state == .waiting else { return }
        state = .running
        samples.removeAll()
        let flag = cancellation
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let gate = ProgressGate()
                try await self.operation { [weak self] transferred, total in
                    guard !flag.isCancelled else { return false }
                    gate.offer(transferred: transferred, total: total) { sent, size in
                        Task { @MainActor [weak self] in self?.record(transferred: sent, total: size, at: Date()) }
                    }
                    return true
                }
                try Task.checkCancellation()
                if flag.isCancelled { throw TransferCancelled() }
                self.state = .finished
            } catch is CancellationError {
                self.state = .cancelled
            } catch is TransferCancelled {
                self.state = .cancelled
            } catch {
                self.state = flag.isCancelled ? .cancelled : .failed((error as? FileTransferError)?.message ?? error.localizedDescription)
            }
            self.speed = 0
            onSettled(self)
        }
    }

    public func cancel() {
        cancellation.cancel()
        task?.cancel()
        if state == .waiting { state = .cancelled }
    }

    /// A fresh task with the same work, for trying a failed transfer again.
    func rerun() -> TransferTask {
        TransferTask(direction: direction, fileName: fileName, remotePath: remotePath, localURL: localURL,
                     expectedSize: expectedSize, operation: operation)
    }

    private func record(transferred: Int64, total: Int64?, at time: Date) {
        self.transferred = transferred
        if let total { self.total = total }
        samples.append((time, transferred))
        samples.removeAll { time.timeIntervalSince($0.time) > 4 }
        if let first = samples.first, time.timeIntervalSince(first.time) >= 0.5 {
            speed = max(0, Double(transferred - first.bytes) / time.timeIntervalSince(first.time))
        }
    }
}

/// One user action that moves files: a dropped folder, a chosen set of files, a download.
/// The list of transfers shows one line per job, however many files it holds.
@MainActor
public final class TransferJob: ObservableObject, Identifiable {
    public let id = UUID()
    public let direction: TransferDirection
    /// The name of the file or folder, or how many items there are.
    public let name: String
    @Published public private(set) var tasks: [TransferTask] = []
    /// Files are still being found inside folders.
    @Published public private(set) var isCollecting = true
    @Published public private(set) var isCancelled = false
    /// Failures about a whole folder rather than a single file, such as one that could not be read.
    @Published public private(set) var notes: [String] = []
    private var observers: [UUID: AnyCancellable] = [:]

    init(direction: TransferDirection, name: String) {
        self.direction = direction
        self.name = name
    }

    public var activeTasks: [TransferTask] { tasks.filter { !$0.state.isTerminal } }
    public var failedTasks: [TransferTask] { tasks.filter { $0.state.isFailure } }
    public var finishedCount: Int { tasks.filter { $0.state == .finished }.count }
    /// True while files may still be added or are being transferred.
    public var isActive: Bool { !isCancelled && (isCollecting || !activeTasks.isEmpty) }
    public var isFailed: Bool { !failedTasks.isEmpty || !notes.isEmpty }

    public var transferredBytes: Int64 { tasks.reduce(0) { $0 + $1.transferred } }

    /// The size of everything in the job, or `nil` while some file's size is unknown.
    public var totalBytes: Int64? {
        guard !tasks.isEmpty else { return nil }
        var sum: Int64 = 0
        for task in tasks {
            guard let total = task.total else { return nil }
            sum += total
        }
        return sum
    }

    /// Bytes per second over all files being transferred right now.
    public var speed: Double { tasks.filter { $0.state == .running }.reduce(0) { $0 + $1.speed } }

    /// How far the whole job is: measured in bytes when every size is known, in files otherwise,
    /// and `nil` when there is nothing to measure yet.
    public var progressFraction: Double? {
        if !isActive && !isFailed { return 1 }
        if let totalBytes, totalBytes > 0 {
            return min(1, Double(transferredBytes) / Double(totalBytes))
        }
        guard !tasks.isEmpty else { return nil }
        return Double(finishedCount) / Double(tasks.count)
    }

    func add(_ task: TransferTask) {
        tasks.append(task)
        observe(task)
    }

    /// Swaps a failed task for the fresh one that repeats its work.
    func replace(_ old: TransferTask, with fresh: TransferTask) {
        observers[old.id] = nil
        if let index = tasks.firstIndex(where: { $0.id == old.id }) {
            tasks[index] = fresh
        } else {
            tasks.append(fresh)
        }
        observe(fresh)
    }

    public func finishCollecting() { isCollecting = false }

    public func note(_ message: String) { notes.append(message) }

    /// Stops the job: its files are cancelled and no more are added.
    func cancel() {
        isCancelled = true
        isCollecting = false
        activeTasks.forEach { $0.cancel() }
    }

    /// A change to any file is a change to the job.
    private func observe(_ task: TransferTask) {
        observers[task.id] = task.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

/// Runs transfers with a bounded number in parallel and exposes them for the UI.
@MainActor
public final class TransferQueue: ObservableObject {
    @Published public private(set) var tasks: [TransferTask] = []
    @Published public private(set) var jobs: [TransferJob] = []
    public var maxConcurrent: Int = 3
    /// Called whenever a transfer finishes, fails or is cancelled (used to refresh listings).
    public var onSettled: ((TransferTask) -> Void)?
    /// Set by the owner, which knows how to rebuild the operation for a failed task.
    public var retryHandler: ((TransferTask) -> Void)?

    public init() {}

    /// Jobs that still transfer or still look for files.
    public var activeCount: Int { jobs.filter(\.isActive).count }

    public var hasVisibleWork: Bool { !jobs.isEmpty }

    /// Opens a group of transfers that the list shows as one line.
    public func makeJob(_ direction: TransferDirection, named name: String) -> TransferJob {
        let job = TransferJob(direction: direction, name: name)
        jobs.append(job)
        return job
    }

    /// Adds a transfer and starts it as soon as there is a free slot. Without a `job` the
    /// transfer gets a line of its own.
    @discardableResult
    public func enqueue(
        _ direction: TransferDirection, fileName: String, remotePath: String, localURL: URL,
        expectedSize: Int64? = nil, job: TransferJob? = nil,
        operation: @escaping @Sendable (@escaping TransferProgress) async throws -> Void
    ) -> TransferTask {
        let task = TransferTask(
            direction: direction, fileName: fileName, remotePath: remotePath, localURL: localURL,
            expectedSize: expectedSize, operation: operation
        )
        tasks.append(task)
        (job ?? makeJob(direction, named: fileName)).add(task)
        pump()
        return task
    }

    /// Enqueues a transfer and suspends until it finished, failed or was cancelled.
    public func perform(
        _ direction: TransferDirection, fileName: String, remotePath: String, localURL: URL,
        expectedSize: Int64? = nil,
        operation: @escaping @Sendable (@escaping TransferProgress) async throws -> Void
    ) async throws {
        let task = enqueue(direction, fileName: fileName, remotePath: remotePath, localURL: localURL,
                           expectedSize: expectedSize, operation: operation)
        for await state in task.$state.dropFirst().values where state.isTerminal {
            if case .failed(let message) = state { throw FileTransferError(message) }
            if state == .cancelled { throw TransferCancelled() }
            return
        }
    }

    public func cancelAll() {
        jobs.forEach { $0.cancel() }
        tasks.filter { !$0.state.isTerminal }.forEach { $0.cancel() }
    }

    public func cancel(_ job: TransferJob) { job.cancel() }

    /// Tries the files that failed in a job again, each as a new transfer.
    public func retryFailures(in job: TransferJob) {
        for task in job.failedTasks {
            let fresh = task.rerun()
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                tasks[index] = fresh
            } else {
                tasks.append(fresh)
            }
            job.replace(task, with: fresh)
        }
        pump()
    }

    /// Forgets every job that is no longer active.
    public func removeFinished() {
        let finished = jobs.filter { !$0.isActive }
        let ids = Set(finished.flatMap(\.tasks).map(\.id))
        jobs.removeAll { job in finished.contains { $0.id == job.id } }
        tasks.removeAll { ids.contains($0.id) }
    }

    func taskSettled(_ task: TransferTask) {
        pump()
        onSettled?(task)
    }

    private func pump() {
        let running = tasks.filter { $0.state == .running }.count
        var slots = max(0, maxConcurrent - running)
        for task in tasks where slots > 0 && task.state == .waiting {
            task.start { [weak self] task in self?.taskSettled(task) }
            slots -= 1
        }
    }
}

/// Lets background threads report progress without flooding the main actor.
private final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func offer(transferred: Int64, total: Int64?, deliver: @escaping @Sendable (Int64, Int64?) -> Void) {
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(last) > 0.25
        if due { last = now }
        lock.unlock()
        guard due else { return }
        deliver(transferred, total)
    }
}

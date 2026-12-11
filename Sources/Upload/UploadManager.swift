import Foundation

// MARK: - UploadManager

/// File-based multipart uploads with optional background `URLSession` support.
///
/// ## Why not `APIClient.uploadRequest`?
/// `APIClient` sends an in-memory `Data` body through a per-call session. That cannot run in a
/// background session (only `uploadTask(with:fromFile:)` with delegate callbacks can) and holds the
/// whole file in RAM. `UploadManager` writes the multipart body to disk and sends it from the file, so
/// a large upload survives app suspension and relaunch.
///
/// ## Features
/// - Background session (`startBackground`) and foreground session (`uploadForeground`)
/// - One upload at a time by default (a new one waits for the running one), or up to
///   `UploadManagerConfig.maximumConcurrentUploads` background uploads at once
/// - Task priority per upload (`UploadRequest.priority`)
/// - Persisted jobs (`UploadJobStore`) and unacknowledged results (`UploadResultStore`)
/// - Cancel-and-replace without reporting the replaced job
/// - Progress observers, active job queries, task diagnostics (`liveTaskStates`), request/response
///   logging through `URLSessionLogger`
/// - Body files that belong to no upload are removed (`removeOrphanBodyFiles`)
///
/// ## Typical use
/// ```swift
/// let manager = UploadManager(config: UploadManagerConfig(
///     backgroundSessionIdentifier: "com.example.upload",
///     storageDirectory: uploadsDirectory,
///     logLevel: .standard))
/// manager.setFinishHandler { result in ... }       // set before the background session is re-attached
/// manager.replayUnacknowledgedResults()            // results delivered while no handler was set
/// try await manager.startBackground(request)       // returns once the transfer has started
/// // AppDelegate:
/// // application(_:handleEventsForBackgroundURLSession:completionHandler:)
/// manager.handleEventsForBackgroundURLSession(identifier: id, completionHandler: completionHandler)
/// ```
public final class UploadManager: NSObject, @unchecked Sendable {

    // MARK: Types

    /// A background start that has not been handed to URLSession yet: it is writing its body file or
    /// waiting for an upload slot. It has no job record and no task, so only this entry knows about it.
    private struct PendingStart {
        let metadata: [String: String]
        /// Set by `cancelJobs`, `cancelAll` and `abandon`. The start then throws `CancellationError`.
        var isCancelled = false
    }

    /// An upload slot held by an upload of this process, from the moment its start may go ahead until
    /// its task has completed.
    private struct Slot {
        let isForeground: Bool
        /// The background task, once it exists. URLSession does not list a task the moment it is
        /// created, so this is how a cancel reaches a task that has only just been started.
        var task: URLSessionTask?
    }

    private enum SlotClaim {
        case claimed
        case busy
        case cancelled
    }

    /// The background tasks that count against the upload slots: the running and the suspended ones.
    private struct LiveTasks: Sendable {
        var count = 0
        var ids: Set<String> = []
    }

    // MARK: Properties

    public let config: UploadManagerConfig

    /// The extension of a job's body file in `storageDirectory`.
    static let bodyFileExtension = "multipart"
    /// Nanoseconds a start sleeps between two looks at the upload slots.
    static let defaultSlotPollInterval: UInt64 = 250_000_000
    private static let standInSessionDescription = "simorgh.upload.background-stand-in"

    private let jobStore: UploadJobStore
    private let resultStore: UploadResultStore
    private let lock = NSLock()
    /// Guards the creation of the two sessions, so that concurrent first uses create each of them once.
    private let sessionLock = NSLock()
    /// Test hook: when set, the background code path runs on a session made from this configuration
    /// instead of a real background session.
    private let backgroundSessionStandIn: URLSessionConfiguration?
    private let slotPollInterval: UInt64

    private var finishHandler: (@Sendable (UploadResult) -> Void)?
    private var waitingForConnectivityHandler: (@Sendable (String?) -> Void)?
    private var backgroundCompletionHandler: (() -> Void)?
    private var progressHandlers: [String: ProgressHandler] = [:]
    private var foregroundContinuations: [Int: CheckedContinuation<UploadResult, Error>] = [:]
    private var foregroundProgressHandlers: [Int: ProgressHandler] = [:]
    private var foregroundJobs: [Int: UploadJob] = [:]
    /// Jobs cancelled because a replacement is starting. Their completion is not reported.
    private var replacedJobIds: Set<String> = []
    private var responseBuffers: [Int: Data] = [:]
    /// The background starts of this process that have no task yet, by job id. An id stays here from
    /// before its body file is written until the task exists or the start gave up.
    private var pendingStarts: [String: PendingStart] = [:]
    /// The uploads of this process that hold an upload slot, by job id. At most
    /// `UploadManagerConfig.maximumConcurrentUploads` background uploads, or one foreground upload.
    private var slots: [String: Slot] = [:]
    /// Background tasks made for a start that was cancelled before the task ran. Their completion is
    /// ignored: the start has cleaned up after itself.
    private var discardedTaskIdentifiers: Set<Int> = []
    /// Background tasks URLSession reported as waiting for connectivity, by job id.
    private var waitingForConnectivityIds: Set<String> = []

    private var createdBackgroundSession: URLSession?
    private var createdForegroundSession: URLSession?

    /// Whether an upload of this process is starting or holds an upload slot. Internal, for tests that
    /// wait until the manager has nothing in flight.
    var hasUploadsInFlight: Bool {
        withLock { !pendingStarts.isEmpty || !slots.isEmpty }
    }

    /// The background session, created on first use. `nil` when background uploads are disabled.
    /// Internal so that tests can reach its tasks.
    var backgroundSession: URLSession? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let session = createdBackgroundSession { return session }
        let session: URLSession
        if let standIn = backgroundSessionStandIn {
            session = URLSession(configuration: standIn, delegate: self, delegateQueue: nil)
            session.sessionDescription = Self.standInSessionDescription
        } else if let identifier = config.backgroundSessionIdentifier {
            session = URLSession(
                configuration: Self.backgroundSessionConfiguration(identifier: identifier, config: config),
                delegate: self,
                delegateQueue: nil
            )
        } else {
            return nil
        }
        createdBackgroundSession = session
        // Body files left behind by an earlier run of the app are found now that its tasks are known.
        sweepOrphanBodyFiles(using: session)
        return session
    }

    private var foregroundSession: URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let session = createdForegroundSession { return session }
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.allowsCellularAccess = config.allowsCellularAccess
        sessionConfig.timeoutIntervalForRequest = config.timeoutIntervalForRequest
        sessionConfig.timeoutIntervalForResource = config.foregroundTimeoutIntervalForResource
        if let classes = config.foregroundProtocolClasses {
            sessionConfig.protocolClasses = classes
        }
        let session = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: nil)
        createdForegroundSession = session
        return session
    }

    /// The configuration of the background session. Internal so that tests can check it without creating
    /// a background session.
    static func backgroundSessionConfiguration(
        identifier: String,
        config: UploadManagerConfig
    ) -> URLSessionConfiguration {
        let sessionConfig = URLSessionConfiguration.background(withIdentifier: identifier)
        sessionConfig.isDiscretionary = false
        sessionConfig.sessionSendsLaunchEvents = true
        sessionConfig.allowsCellularAccess = config.allowsCellularAccess
        sessionConfig.timeoutIntervalForRequest = config.timeoutIntervalForRequest
        sessionConfig.timeoutIntervalForResource = config.backgroundTimeoutIntervalForResource
        sessionConfig.waitsForConnectivity = config.waitsForConnectivity
        if config.uploadSlotCount > 1 {
            // Uploads to one host (an S3 bucket) each need a connection of their own.
            sessionConfig.httpMaximumConnectionsPerHost = max(
                config.uploadSlotCount,
                sessionConfig.httpMaximumConnectionsPerHost
            )
        }
        return sessionConfig
    }

    // MARK: Init

    public init(
        config: UploadManagerConfig,
        jobStore: UploadJobStore? = nil,
        resultStore: UploadResultStore? = nil
    ) {
        self.config = config
        self.jobStore = jobStore ?? FileUploadJobStore(directory: config.storageDirectory)
        self.resultStore = resultStore ?? FileUploadResultStore(directory: config.storageDirectory)
        self.backgroundSessionStandIn = nil
        self.slotPollInterval = Self.defaultSlotPollInterval
        super.init()
    }

    /// Test hook: a manager whose background code path (`startBackground`, the upload slots, the finish
    /// handler) runs on a session made from `backgroundSessionStandIn`, for example an ephemeral
    /// configuration with `URLProtocol` classes. A real background session takes no `URLProtocol` and
    /// needs the system's transfer daemon, so it cannot run in a unit test. `slotPollInterval` lets a test
    /// look at the upload slots more often than every 250 ms.
    init(
        config: UploadManagerConfig,
        jobStore: UploadJobStore? = nil,
        resultStore: UploadResultStore? = nil,
        backgroundSessionStandIn: URLSessionConfiguration,
        slotPollInterval: UInt64 = UploadManager.defaultSlotPollInterval
    ) {
        self.config = config
        self.jobStore = jobStore ?? FileUploadJobStore(directory: config.storageDirectory)
        self.resultStore = resultStore ?? FileUploadResultStore(directory: config.storageDirectory)
        self.backgroundSessionStandIn = backgroundSessionStandIn
        self.slotPollInterval = slotPollInterval
        super.init()
    }

    // MARK: Finish handler

    /// Called once per finished background upload (not for replaced jobs). Every result is stored until
    /// `acknowledge(id:)`, also when no handler is set (a result delivered at cold launch, before the
    /// app is ready, is never lost).
    public func setFinishHandler(_ handler: (@Sendable (UploadResult) -> Void)?) {
        withLock { finishHandler = handler }
    }

    /// Called with the job id when a foreground upload waits for a network connection
    /// (`waitsForConnectivity`). URLSession never reports this for background sessions.
    public func setWaitingForConnectivityHandler(_ handler: (@Sendable (String?) -> Void)?) {
        withLock { waitingForConnectivityHandler = handler }
    }

    /// Delivers every stored, unacknowledged result to the finish handler again.
    public func replayUnacknowledgedResults() {
        let handler = withLock { finishHandler }
        for stored in resultStore.loadAll() {
            handler?(stored.result)
        }
    }

    /// Results delivered but not yet acknowledged.
    public func unacknowledgedResults() -> [UploadResult] {
        resultStore.loadAll().map(\.result)
    }

    /// Drops a stored result once the app handled it.
    public func acknowledge(id: String) {
        resultStore.remove(id: id)
    }

    // MARK: Background session lifecycle

    /// Store the completion handler iOS passes to
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    public func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        withLock { backgroundCompletionHandler = handler }
    }

    /// Re-creates the background session so iOS can deliver pending events to the delegate, and removes
    /// the body files that belong to no upload (see `removeOrphanBodyFiles(keeping:)`).
    public func reattachBackgroundSession() {
        sessionLock.lock()
        let existed = createdBackgroundSession != nil
        sessionLock.unlock()
        // Creating the session already looks for orphan body files.
        guard let session = backgroundSession, existed else { return }
        sweepOrphanBodyFiles(using: session)
    }

    /// Convenience for the AppDelegate callback. Returns `false` when `identifier` is not this manager's.
    @discardableResult
    public func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) -> Bool {
        guard identifier == config.backgroundSessionIdentifier else { return false }
        setBackgroundCompletionHandler(completionHandler)
        reattachBackgroundSession()
        return true
    }

    // MARK: Queries

    public func pendingJobs() -> [UploadJob] {
        jobStore.loadJobs()
    }

    public func job(id: String) -> UploadJob? {
        jobStore.loadJobs().first { $0.id == id }
    }

    /// Where a job's multipart body is kept inside `storageDirectory`.
    public func bodyFileURL(forJobId id: String) -> URL {
        config.storageDirectory.appendingPathComponent("\(id).\(Self.bodyFileExtension)", isDirectory: false)
    }

    /// Observes byte progress of a background upload while the app is in the foreground.
    public func setProgressHandler(id: String, handler: ProgressHandler?) {
        withLock {
            if let handler {
                progressHandlers[id] = handler
            } else {
                progressHandlers.removeValue(forKey: id)
            }
        }
    }

    /// Ids of background tasks URLSession still has.
    public func activeJobIds() async -> Set<String> {
        guard let session = backgroundSession else { return [] }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: Set(tasks.compactMap(\.taskDescription)))
            }
        }
    }

    /// Bytes sent so far for a running background upload.
    public func bytesSent(id: String) async -> (sent: Int64, expected: Int64)? {
        guard let session = backgroundSession else { return nil }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                guard let task = tasks.first(where: { $0.taskDescription == id }) else {
                    continuation.resume(returning: nil)
                    return
                }
                let expected = task.countOfBytesExpectedToSend
                guard expected > 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: (task.countOfBytesSent, expected))
            }
        }
    }

    /// What URLSession is doing with each task the background session still has, oldest task first.
    ///
    /// A diagnostic: it tells a task that is sending from one the system holds back, and shows the
    /// transfers started before a relaunch. A start that is still waiting for an upload slot has no task
    /// yet and is not listed. Empty when background uploads are disabled.
    public func liveTaskStates() async -> [UploadTaskState] {
        guard let session = backgroundSession else { return [] }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                let waiting = self.withLock { self.waitingForConnectivityIds }
                let states = tasks
                    .sorted { $0.taskIdentifier < $1.taskIdentifier }
                    .compactMap { task -> UploadTaskState? in
                        guard let id = task.taskDescription else { return nil }
                        return UploadTaskState(
                            id: id,
                            state: task.state,
                            countOfBytesSent: task.countOfBytesSent,
                            countOfBytesExpectedToSend: task.countOfBytesExpectedToSend,
                            isWaitingForConnectivity: waiting.contains(id),
                            priority: task.priority
                        )
                    }
                continuation.resume(returning: states)
            }
        }
    }

    // MARK: Body files

    /// Deletes the body files in `storageDirectory` that belong to no upload, and returns their job ids.
    ///
    /// A body file (`<job id>.multipart`) is an orphan when no job is stored for its id, the background
    /// session has no task for it, and no start of this process is using it. That is what a start leaves
    /// behind when the app is terminated while it waits for an upload slot. For a raw body the file is a
    /// copy of the whole upload.
    ///
    /// The manager does this on its own when it creates the background session and in
    /// `reattachBackgroundSession()`. Call it to clean up at another time.
    ///
    /// - Parameter ids: Job ids whose body file is kept whatever the manager knows about them.
    @discardableResult
    public func removeOrphanBodyFiles(keeping ids: Set<String> = []) async -> [String] {
        let live = await activeJobIds()
        return deleteOrphanBodyFiles(keeping: ids.union(live))
    }

    /// Removes the orphan body files once the session has listed its tasks.
    private func sweepOrphanBodyFiles(using session: URLSession) {
        session.getAllTasks { tasks in
            self.deleteOrphanBodyFiles(keeping: Set(tasks.compactMap(\.taskDescription)))
        }
    }

    /// - Parameter kept: Ids that keep their body file: the session's tasks and the caller's own list.
    @discardableResult
    private func deleteOrphanBodyFiles(keeping kept: Set<String>) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: config.storageDirectory,
            includingPropertiesForKeys: [.isRegularFileKey]
        )) ?? []
        let bodyFiles = files.filter { file in
            file.pathExtension == Self.bodyFileExtension
                && (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
        guard !bodyFiles.isEmpty else { return [] }
        let stored = Set(jobStore.loadJobs().map(\.id))
        var removed: [String] = []
        for file in bodyFiles {
            let id = file.deletingPathExtension().lastPathComponent
            guard !kept.contains(id), !stored.contains(id) else { continue }
            // Checked and deleted in one step: a start registers itself before it writes its body, so a
            // file with no pending start and no slot here is not one this process is about to send.
            let deleted = withLock { () -> Bool in
                guard pendingStarts[id] == nil, slots[id] == nil else { return false }
                return (try? FileManager.default.removeItem(at: file)) != nil
            }
            if deleted { removed.append(id) }
        }
        if !removed.isEmpty {
            URLSessionLogger.shared.logUploadEvent(
                "ORPHAN BODY FILES REMOVED",
                url: config.storageDirectory,
                detail: "count=\(removed.count)",
                logLevel: config.logLevel
            )
        }
        return removed.sorted()
    }

    // MARK: Cancel

    /// Cancels the background jobs whose metadata matches, so a replacement can be the only job.
    /// The cancelled jobs' results are not reported. Returns their ids.
    ///
    /// A matching start that is still waiting for an upload slot is cancelled as well: its
    /// `startBackground` call throws `CancellationError` and its body file is removed.
    public func cancelJobs(matching predicate: @Sendable ([String: String]) -> Bool) async -> [String] {
        // Starts without a task yet are known only to this process. The stored jobs are read after them,
        // so a start that gets its task in between is found as a stored job.
        let waiting = withLock { pendingStarts.mapValues(\.metadata) }
        let waitingIds = Set(waiting.filter { predicate($0.value) }.keys)
        let storedIds = Set(jobStore.loadJobs().filter { predicate($0.metadata) }.map(\.id))
        guard !(waitingIds.isEmpty && storedIds.isEmpty) else { return [] }

        let (stopped, replaced, ownTasks) = withLock { () -> (Set<String>, Set<String>, [URLSessionTask]) in
            var stopped: Set<String> = []
            var replaced = storedIds
            for id in storedIds.union(waitingIds) {
                if pendingStarts[id] != nil {
                    // Still starting: it stops on its own and removes what it wrote.
                    pendingStarts[id]?.isCancelled = true
                    stopped.insert(id)
                    replaced.remove(id)
                } else if slots[id]?.task != nil {
                    // Its task was made after the stored jobs were read.
                    replaced.insert(id)
                }
            }
            replacedJobIds.formUnion(replaced)
            for id in replaced.union(stopped) { progressHandlers.removeValue(forKey: id) }
            return (stopped, replaced, replaced.compactMap { slots[$0]?.task })
        }
        ownTasks.forEach { $0.cancel() }

        let cancelled = Array(replaced.union(stopped))
        guard let session = backgroundSession else {
            for id in replaced { removeJobAndBody(id: id) }
            withLock { replacedJobIds.subtract(replaced) }
            return cancelled
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.getAllTasks { tasks in
                var missing: [String] = []
                for id in replaced {
                    let listed = tasks.filter { $0.taskDescription == id }
                    listed.forEach { $0.cancel() }
                    // No task in the session, and none of this process whose completion is still to come:
                    // nothing would ever report this job, so it is dropped here.
                    if listed.isEmpty, self.withLock({ self.slots[id] == nil }) {
                        missing.append(id)
                        self.removeJobAndBody(id: id)
                    }
                }
                if !missing.isEmpty {
                    self.withLock { self.replacedJobIds.subtract(missing) }
                }
                continuation.resume()
            }
        }
        return cancelled
    }

    /// Drops a job record and its body file when URLSession no longer has a matching task. A start with
    /// this id that is still waiting for an upload slot is cancelled: its `startBackground` call throws
    /// `CancellationError` and removes the body file.
    public func abandon(id: String) {
        let starting = withLock { () -> Bool in
            progressHandlers.removeValue(forKey: id)
            guard pendingStarts[id] != nil else { return false }
            pendingStarts[id]?.isCancelled = true
            return true
        }
        guard starting else {
            removeJobAndBody(id: id)
            return
        }
        // The start removes its body file itself when it stops. Taking the file away under it would
        // leave it with a task to create for a file that is gone.
        jobStore.remove(id: id)
    }

    /// Cancels the running foreground uploads. Their `uploadForeground` calls throw `CancellationError`.
    public func cancelForegroundUploads() {
        foregroundSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        let continuations = withLock { () -> [CheckedContinuation<UploadResult, Error>] in
            let all = Array(foregroundContinuations.values)
            foregroundContinuations.removeAll()
            foregroundProgressHandlers.removeAll()
            foregroundJobs.removeAll()
            responseBuffers.removeAll()
            return all
        }
        for continuation in continuations {
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Cancels foreground and background uploads (logout, 401). Background starts that are still waiting
    /// for an upload slot are cancelled too: their `startBackground` calls throw `CancellationError`.
    public func cancelAll() {
        cancelForegroundUploads()
        let ownTasks = withLock { () -> [URLSessionTask] in
            for id in pendingStarts.keys { pendingStarts[id]?.isCancelled = true }
            return slots.values.compactMap(\.task)
        }
        ownTasks.forEach { $0.cancel() }
        backgroundSession?.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
    }

    // MARK: Start

    /// Builds the body, persists the job and starts a background transfer. Returns once the task runs.
    /// The result arrives through the finish handler, also after a relaunch.
    ///
    /// The call waits while `UploadManagerConfig.maximumConcurrentUploads` background uploads are already
    /// live, or a foreground upload is running. Cancelling the calling `Task` while it waits throws
    /// `CancellationError`, and so does `cancelJobs`, `cancelAll` or `abandon` for this job. Nothing is
    /// left behind in that case, and no result is reported.
    ///
    /// The body file has to stay in place until the task runs. When something else deleted it during the
    /// wait, the call throws `UploadFailure.invalidRequest`.
    public func startBackground(_ request: UploadRequest) async throws {
        guard let session = backgroundSession else { throw UploadFailure.invalidRequest }
        let (urlRequest, bodyURL) = try await prepareBackgroundStart(request)
        try commitBackgroundStart(request, urlRequest: urlRequest, bodyURL: bodyURL, session: session)
    }

    /// Stores the job and hands a prepared start to URLSession. Throws `CancellationError`, leaving
    /// nothing behind, when the start was cancelled (`cancelJobs`, `cancelAll`, `abandon`) after it got
    /// its upload slot, and `UploadFailure.invalidRequest` when its body file is gone.
    func commitBackgroundStart(
        _ request: UploadRequest,
        urlRequest: URLRequest,
        bodyURL: URL,
        session: URLSession
    ) throws {
        // A background session raises an Objective-C exception for an upload task whose file cannot be
        // read. A body file that was deleted while the start waited for its slot ends the start here.
        guard FileManager.default.isReadableFile(atPath: bodyURL.path) else {
            let cancelled = withLock { () -> Bool in
                let cancelled = pendingStarts.removeValue(forKey: request.id)?.isCancelled ?? false
                if slots[request.id]?.isForeground == false { slots[request.id] = nil }
                return cancelled
            }
            if cancelled { throw CancellationError() }
            throw UploadFailure.invalidRequest
        }
        jobStore.upsert(UploadJob(request: request, bodyFileName: bodyURL.lastPathComponent))
        let task = session.uploadTask(with: urlRequest, fromFile: bodyURL)
        task.taskDescription = request.id
        if let priority = request.resolvedPriority {
            task.priority = priority
        }
        // The start stops being pending and its task becomes cancellable in one step, so a cancel sees
        // either a start to stop or a task to cancel.
        let cancelled = withLock { () -> Bool in
            let cancelled = pendingStarts.removeValue(forKey: request.id)?.isCancelled ?? false
            if cancelled {
                discardedTaskIdentifiers.insert(task.taskIdentifier)
            } else {
                slots[request.id]?.task = task
            }
            return cancelled
        }
        guard !cancelled else {
            task.cancel()
            removeJobAndBody(id: request.id)
            releaseSlot(id: request.id, foreground: false)
            throw CancellationError()
        }
        task.resume()
    }

    /// Writes the body file into `storageDirectory` and waits for an upload slot. On return the start
    /// holds a slot and is still registered as pending, until `commitBackgroundStart` hands it to
    /// URLSession.
    ///
    /// When the body cannot be written, or the wait is cancelled, the body file is removed again: no job
    /// is stored for it yet, so nothing else would ever delete it. A file that belongs to a stored job
    /// with the same id is left alone.
    func prepareBackgroundStart(_ request: UploadRequest) async throws -> (urlRequest: URLRequest, bodyURL: URL) {
        guard Self.isSafeJobId(request.id) else { throw UploadFailure.invalidRequest }
        try await registerPendingStart(request)
        let bodyURL = bodyFileURL(forJobId: request.id)
        try? FileManager.default.createDirectory(at: config.storageDirectory, withIntermediateDirectories: true)
        do {
            let urlRequest = try buildRequest(request, bodyURL: bodyURL)
            URLSessionLogger.shared.logRequest(urlRequest, logLevel: config.logLevel)
            try await acquireSlot(id: request.id, foreground: false)
            return (urlRequest, bodyURL)
        } catch {
            if job(id: request.id) == nil {
                try? FileManager.default.removeItem(at: bodyURL)
            }
            // Last, so the id counts as in use until its body file is gone.
            withLock { pendingStarts[request.id] = nil }
            throw error
        }
    }

    /// Uploads in the foreground session and waits for the result. A failed upload is returned as an
    /// `UploadResult` with `failure` set; only cancellation throws.
    ///
    /// A foreground upload runs alone: it waits until no background task is live and no other foreground
    /// upload runs, and a background start waits while it runs.
    public func uploadForeground(
        _ request: UploadRequest,
        progress: ProgressHandler? = nil
    ) async throws -> UploadResult {
        guard Self.isSafeJobId(request.id) else { throw UploadFailure.invalidRequest }
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-body-\(request.id).multipart", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        let urlRequest = try buildRequest(request, bodyURL: bodyURL)

        URLSessionLogger.shared.logRequest(urlRequest, logLevel: config.logLevel)

        try await acquireSlot(id: request.id, foreground: true)
        let job = UploadJob(request: request, bodyFileName: nil)
        let session = foregroundSession
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UploadResult, Error>) in
            let task = session.uploadTask(with: urlRequest, fromFile: bodyURL)
            task.taskDescription = request.id
            if let priority = request.resolvedPriority {
                task.priority = priority
            }
            withLock {
                foregroundContinuations[task.taskIdentifier] = continuation
                foregroundProgressHandlers[task.taskIdentifier] = progress
                foregroundJobs[task.taskIdentifier] = job
            }
            task.resume()
        }
    }

    // MARK: Internals

    private func buildRequest(_ request: UploadRequest, bodyURL: URL) throws -> URLRequest {
        if let rawBody = request.rawBody {
            try RawFileBodyWriter.write(rawBody, to: bodyURL)
            var urlRequest = request.urlRequest
            urlRequest.setValue(rawBody.contentType, forHTTPHeaderField: "Content-Type")
            return urlRequest
        }
        let boundary: String
        do {
            boundary = try MultipartFileBodyWriter.write(
                textParts: request.textParts,
                fileParts: request.fileParts,
                to: bodyURL
            )
        } catch let failure as UploadFailure {
            throw failure
        } catch {
            throw error
        }
        var urlRequest = request.urlRequest
        urlRequest.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return urlRequest
    }

    @discardableResult
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Whether `id` names a body file inside the storage directory. An id with a path separator would
    /// point somewhere else.
    private static func isSafeJobId(_ id: String) -> Bool {
        !id.contains("/")
    }

    private func removeJobAndBody(id: String) {
        jobStore.remove(id: id)
        guard Self.isSafeJobId(id) else { return }
        try? FileManager.default.removeItem(at: bodyFileURL(forJobId: id))
    }

    /// Registers `request` as a start in progress before its body file is written, so that the file is
    /// known to belong to an upload. Waits while another upload of this process still uses the same id.
    private func registerPendingStart(_ request: UploadRequest) async throws {
        while true {
            let registered = withLock { () -> Bool in
                guard pendingStarts[request.id] == nil, slots[request.id] == nil else { return false }
                pendingStarts[request.id] = PendingStart(metadata: request.metadata)
                return true
            }
            if registered { return }
            if Task.isCancelled { throw CancellationError() }
            try? await Task.sleep(nanoseconds: slotPollInterval)
        }
    }

    /// Takes an upload slot, waiting until one is free. The slot is held until the upload's task
    /// completes (`releaseSlot`), or until its start gives up.
    private func acquireSlot(id: String, foreground: Bool) async throws {
        while true {
            // The tasks are listed first and the slot is claimed under the lock afterwards. A task made
            // since the listing has a slot of its own by then, so the two together never count too few.
            let live = await liveBackgroundTasks()
            switch withLock({ claimSlot(id: id, foreground: foreground, live: live) }) {
            case .claimed: return
            case .cancelled: throw CancellationError()
            case .busy: break
            }
            if Task.isCancelled { throw CancellationError() }
            try? await Task.sleep(nanoseconds: slotPollInterval)
        }
    }

    /// Claims a slot for `id` when the rules allow it. Call with the lock held.
    ///
    /// - A foreground upload runs alone: no slot is held and no background task is live.
    /// - A background upload needs a free slot and no foreground upload. The slots in use are the live
    ///   background tasks plus the slots of this process whose task is not listed as live (not created
    ///   yet, or cancelled and not completed yet).
    private func claimSlot(id: String, foreground: Bool, live: LiveTasks) -> SlotClaim {
        if foreground {
            guard slots.isEmpty, foregroundJobs.isEmpty, live.count == 0 else { return .busy }
            slots[id] = Slot(isForeground: true, task: nil)
            return .claimed
        }
        if pendingStarts[id]?.isCancelled == true { return .cancelled }
        let foregroundRunning = !foregroundJobs.isEmpty || slots.values.contains { $0.isForeground }
        let unlisted = slots.keys.filter { !live.ids.contains($0) }.count
        guard !foregroundRunning, live.count + unlisted < config.uploadSlotCount else { return .busy }
        slots[id] = Slot(isForeground: false, task: nil)
        return .claimed
    }

    private func releaseSlot(id: String, foreground: Bool) {
        withLock {
            if slots[id]?.isForeground == foreground { slots[id] = nil }
        }
    }

    private func liveBackgroundTasks() async -> LiveTasks {
        guard let session = backgroundSession else { return LiveTasks() }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                var live = LiveTasks()
                for task in tasks where task.state == .running || task.state == .suspended {
                    live.count += 1
                    if let id = task.taskDescription { live.ids.insert(id) }
                }
                continuation.resume(returning: live)
            }
        }
    }

    private func isBackground(_ session: URLSession) -> Bool {
        if backgroundSessionStandIn != nil {
            return session.sessionDescription == Self.standInSessionDescription
        }
        guard let identifier = config.backgroundSessionIdentifier else { return false }
        return session.configuration.identifier == identifier
    }
}

// MARK: - URLSession delegates

extension UploadManager: URLSessionTaskDelegate, URLSessionDataDelegate {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let progress = totalBytesExpectedToSend > 0
            ? Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            : 0
        let handler = withLock { () -> ProgressHandler? in
            if isBackground(session) {
                guard let id = task.taskDescription else { return nil }
                // Bytes are moving, so the task has its connection.
                waitingForConnectivityIds.remove(id)
                return progressHandlers[id]
            }
            return foregroundProgressHandlers[task.taskIdentifier]
        }
        handler?(progress, totalBytesSent, totalBytesExpectedToSend)
    }

    public func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        URLSessionLogger.shared.logUploadEvent(
            "WAITING FOR CONNECTIVITY",
            url: task.originalRequest?.url,
            detail: task.taskDescription.map { "id=\($0)" },
            logLevel: config.logLevel
        )
        let handler = withLock { () -> (@Sendable (String?) -> Void)? in
            if isBackground(session), let id = task.taskDescription {
                waitingForConnectivityIds.insert(id)
            }
            return waitingForConnectivityHandler
        }
        handler?(task.taskDescription)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        withLock {
            var buffer = responseBuffers[dataTask.taskIdentifier] ?? Data()
            buffer.append(data)
            responseBuffers[dataTask.taskIdentifier] = buffer
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let background = isBackground(session)
        let (buffer, discarded) = withLock { () -> (Data?, Bool) in
            let buffer = responseBuffers.removeValue(forKey: task.taskIdentifier)
            let discarded = background && discardedTaskIdentifiers.remove(task.taskIdentifier) != nil
            return (buffer, discarded)
        }
        // The task of a start that was cancelled before the task ran. That start cleaned up after itself.
        if discarded { return }
        URLSessionLogger.shared.logResponse(task.response, data: buffer, error: error, logLevel: config.logLevel)

        let id = task.taskDescription ?? "unknown"
        if background {
            completeBackground(
                id: id,
                statusCode: (task.response as? HTTPURLResponse)?.statusCode,
                responseBody: buffer,
                bytesSent: task.countOfBytesSent,
                bytesExpected: task.countOfBytesExpectedToSend,
                error: error
            )
        } else {
            releaseSlot(id: id, foreground: true)
            completeForeground(id: id, task: task, buffer: buffer, error: error)
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard isBackground(session) else { return }
        let handler = withLock { () -> (() -> Void)? in
            let handler = backgroundCompletionHandler
            backgroundCompletionHandler = nil
            return handler
        }
        DispatchQueue.main.async { handler?() }
    }

    /// Evaluates and reports a finished background task, and gives up its upload slot. Takes the task's
    /// values instead of the task, so tests can drive a completion (also one that arrives after a
    /// relaunch) without a live background task.
    func completeBackground(
        id: String,
        statusCode: Int?,
        responseBody: Data?,
        bytesSent: Int64,
        bytesExpected: Int64,
        error: Error?
    ) {
        let job = jobStore.loadJobs().first { $0.id == id }
        // The job is over, replaced or not. Its record and body file go first, so the id is still in
        // use (it holds its slot) until they are gone.
        removeJobAndBody(id: id)
        // The slot is given up in the same step that takes the replaced mark: while an upload of this
        // process holds its slot, `cancelJobs` can rely on this completion to take the mark.
        let replaced = withLock { () -> Bool in
            progressHandlers.removeValue(forKey: id)
            waitingForConnectivityIds.remove(id)
            if slots[id]?.isForeground == false { slots[id] = nil }
            return replacedJobIds.remove(id) != nil
        }
        if replaced { return }

        let outcome = UploadCompletion.evaluate(
            transportError: error != nil,
            transportDescription: error?.localizedDescription ?? "",
            httpStatusCode: statusCode,
            responseBody: responseBody,
            bytesSent: bytesSent,
            bytesExpected: bytesExpected,
            acceptsEmptyResponseBody: job?.acceptsEmptyResponseBody ?? false
        )
        let failure: UploadFailure?
        if case .failure(let reason) = outcome { failure = reason } else { failure = nil }
        let result = UploadResult(
            id: id,
            metadata: job?.metadata ?? [:],
            statusCode: statusCode,
            responseBody: responseBody,
            bytesSent: bytesSent,
            bytesExpected: bytesExpected,
            failure: failure,
            transportError: error
        )

        resultStore.save(PersistedUploadResult(result))
        let handler = withLock { finishHandler }
        handler?(result)
    }

    private func completeForeground(id: String, task: URLSessionTask, buffer: Data?, error: Error?) {
        let (continuation, job) = withLock { () -> (CheckedContinuation<UploadResult, Error>?, UploadJob?) in
            foregroundProgressHandlers.removeValue(forKey: task.taskIdentifier)
            return (
                foregroundContinuations.removeValue(forKey: task.taskIdentifier),
                foregroundJobs.removeValue(forKey: task.taskIdentifier)
            )
        }
        guard let continuation else { return }

        let http = task.response as? HTTPURLResponse
        // Foreground gates: no full-send check (the connection is live, the response decides).
        let outcome = UploadCompletion.evaluate(
            transportError: error != nil,
            transportDescription: error?.localizedDescription ?? "",
            httpStatusCode: http?.statusCode,
            responseBody: buffer,
            bytesSent: 0,
            bytesExpected: 0,
            acceptsEmptyResponseBody: job?.acceptsEmptyResponseBody ?? false
        )
        let failure: UploadFailure?
        if case .failure(let reason) = outcome { failure = reason } else { failure = nil }
        continuation.resume(returning: UploadResult(
            id: id,
            metadata: job?.metadata ?? [:],
            statusCode: http?.statusCode,
            responseBody: buffer,
            bytesSent: task.countOfBytesSent,
            bytesExpected: task.countOfBytesExpectedToSend,
            failure: failure,
            transportError: error
        ))
    }
}

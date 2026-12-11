import Network
import XCTest
@testable import Simorgh

// MARK: - Helpers

/// Holds every upload until the test answers it, so an upload stays live for as long as a test needs.
/// Uploads are told apart by the last path component of their URL.
final class GatedUploadProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var loading: [String: GatedUploadProtocol] = [:]
    nonisolated(unsafe) private static var priorities: [String: Float] = [:]
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        loading = [:]
        priorities = [:]
        lock.unlock()
    }

    /// Names of the uploads URLSession is loading and the test has not answered yet.
    static func loadingNames() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(loading.keys)
    }

    static func isLoading(_ name: String) -> Bool {
        loadingNames().contains(name)
    }

    /// The priority the upload's task had when URLSession started to load it.
    static func priority(of name: String) -> Float? {
        lock.lock()
        defer { lock.unlock() }
        return priorities[name]
    }

    /// Answers the upload `name`. Returns `false` when no such upload is loading.
    @discardableResult
    static func finish(_ name: String, status: Int = 200, body: Data = Data()) -> Bool {
        lock.lock()
        let instance = loading.removeValue(forKey: name)
        lock.unlock()
        guard let instance, let url = instance.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { return false }
        instance.client?.urlProtocol(instance, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            instance.client?.urlProtocol(instance, didLoad: body)
        }
        instance.client?.urlProtocolDidFinishLoading(instance)
        return true
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let name = request.url?.lastPathComponent ?? ""
        Self.lock.lock()
        Self.loading[name] = self
        Self.priorities[name] = task?.priority
        Self.lock.unlock()
    }

    override func stopLoading() {
        let name = request.url?.lastPathComponent ?? ""
        Self.lock.lock()
        if Self.loading[name] === self {
            Self.loading[name] = nil
        }
        Self.lock.unlock()
    }
}

/// A small HTTP server on the loopback interface, for the test that needs real bytes on a socket: a
/// `URLProtocol` stub never moves a task's byte counters. It reads a request's whole body, then holds its
/// `200 OK` with no body (what S3 answers to a presigned `PUT`) until `respond()`.
final class LoopbackUploadServer: @unchecked Sendable {
    /// One request being read. Only touched on the server's queue.
    private final class Request: @unchecked Sendable {
        var head = Data()
        var contentLength: Int?
        var bodyReceived = 0

        var isComplete: Bool {
            contentLength.map { bodyReceived >= $0 } ?? false
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "simorgh.tests.loopback-upload-server")
    private let lock = NSLock()
    private var received = 0
    private var connections: [NWConnection] = []
    private var awaitingResponse: [NWConnection] = []
    private var responds = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Body bytes read so far, over all requests.
    var bodyBytesReceived: Int {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    /// Starts listening and returns the port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Answers the requests whose body has arrived, and every later one as soon as its body has.
    func respond() {
        lock.lock()
        responds = true
        let waiting = awaitingResponse
        awaitingResponse = []
        lock.unlock()
        waiting.forEach(sendResponse)
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections = []
        awaitingResponse = []
        lock.unlock()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receive(on: connection, into: Request())
    }

    private func receive(on connection: NWConnection, into request: Request) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.consume(data, into: request)
            }
            if request.isComplete {
                self.bodyArrived(on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, into: request)
            }
        }
    }

    private func consume(_ data: Data, into request: Request) {
        var bodyBytes = data.count
        if request.contentLength == nil {
            request.head.append(data)
            guard let headEnd = request.head.range(of: Data("\r\n\r\n".utf8)) else { return }
            let head = String(decoding: request.head[..<headEnd.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
            request.contentLength = length ?? 0
            bodyBytes = request.head.count - headEnd.upperBound
            request.head = Data()
        }
        request.bodyReceived += bodyBytes
        lock.lock()
        received += bodyBytes
        lock.unlock()
    }

    private func bodyArrived(on connection: NWConnection) {
        lock.lock()
        let respondNow = responds
        if !respondNow {
            awaitingResponse.append(connection)
        }
        lock.unlock()
        if respondNow {
            sendResponse(on: connection)
        }
    }

    private func sendResponse(on connection: NWConnection) {
        let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private struct WaitTimedOut: Error, CustomStringConvertible {
    let description: String
}

/// Polls `condition` until it holds. Throws when it does not within `timeout`, so a test fails instead of
/// hanging on an upload that never starts.
private func waitUntil(
    _ what: String,
    timeout: TimeInterval = 10,
    _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    throw WaitTimedOut(description: "timed out waiting for \(what)")
}

/// A call running in a task of its own. A test reads its result with a time limit instead of awaiting the
/// task, so a start that never gets its slot fails the test and does not hang it.
private final class RunningCall<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Value, Error>?
    private var task: Task<Void, Never>?

    init(_ operation: @escaping @Sendable () async throws -> Value) {
        let task = Task {
            let outcome: Result<Value, Error>
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            self.record(outcome)
        }
        lock.lock()
        self.task = task
        lock.unlock()
    }

    private func record(_ outcome: Result<Value, Error>) {
        lock.lock()
        self.outcome = outcome
        lock.unlock()
    }

    private var currentOutcome: Result<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }

    var hasEnded: Bool {
        currentOutcome != nil
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// What the call returned. Throws what the call threw, or `WaitTimedOut` when it has not ended in time.
    @discardableResult
    func value(timeout: TimeInterval = 10) async throws -> Value {
        try await waitUntil("the call to end", timeout: timeout) { self.hasEnded }
        guard let outcome = currentOutcome else { throw WaitTimedOut(description: "the call has no outcome") }
        return try outcome.get()
    }
}

// MARK: - Tests

/// Upload slots, task priority, body file cleanup and task diagnostics of the background code path.
///
/// A real background session takes no `URLProtocol` and needs the system's transfer daemon, so these tests
/// run that code path on a stand-in session (`UploadManager.init(config:backgroundSessionStandIn:)`).
final class UploadConcurrencyTests: XCTestCase {
    /// How often the managers under test look at the upload slots.
    private static let pollInterval: UInt64 = 10_000_000
    /// Long enough for a waiting start to have looked at the slots many times.
    private static let settleTime: UInt64 = 200_000_000

    private var directory: URL!
    private var managers: [UploadManager] = []
    private var starts: [RunningCall<Void>] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("simorgh-upload-concurrency-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        GatedUploadProtocol.reset()
    }

    override func tearDown() async throws {
        // Nothing may stay in flight, or waiting for a slot, after its test. A cancelled upload still writes
        // to the stores when it completes, so the directory is removed only once every manager is idle.
        starts.forEach { $0.cancel() }
        starts = []
        for manager in managers {
            manager.cancelAll()
            try? await waitUntil("the manager to be idle") { !manager.hasUploadsInFlight }
            // The delegate call that gave up the last slot may still be saving its result. The delegate
            // queue is serial, so it has returned by the time this operation runs.
            if let delegateQueue = manager.backgroundSession?.delegateQueue {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    delegateQueue.addOperation { continuation.resume() }
                }
            }
        }
        managers = []
        try? FileManager.default.removeItem(at: directory)
    }

    private var storeDirectory: URL {
        directory.appendingPathComponent("store", isDirectory: true)
    }

    /// A manager whose background code path runs on a stand-in session. With `gated` the uploads are held
    /// by `GatedUploadProtocol`, without it they go to the network.
    private func makeManager(slots: Int? = nil, gated: Bool = true) -> UploadManager {
        let standIn = URLSessionConfiguration.ephemeral
        if gated {
            standIn.protocolClasses = [GatedUploadProtocol.self]
        }
        var config = UploadManagerConfig(
            storageDirectory: storeDirectory,
            foregroundProtocolClasses: [GatedUploadProtocol.self]
        )
        if let slots {
            config.maximumConcurrentUploads = slots
        }
        let manager = UploadManager(
            config: config,
            backgroundSessionStandIn: standIn,
            slotPollInterval: Self.pollInterval
        )
        managers.append(manager)
        return manager
    }

    /// A raw-body `PUT` of a small file, the shape of an upload to an S3 presigned URL. `id` is also the last
    /// path component of the URL, which is how `GatedUploadProtocol` names the upload.
    private func makeUpload(
        _ id: String,
        contents: String = "VIDEO-BYTES",
        priority: Float? = nil
    ) throws -> UploadRequest {
        let file = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        try Data(contents.utf8).write(to: file)
        var put = URLRequest(url: URL(string: "https://bucket.test/clips/\(id)")!)
        put.httpMethod = "PUT"
        return UploadRequest(
            id: id,
            urlRequest: put,
            rawBody: UploadRawBody(fileURL: file, contentType: "video/mp4"),
            metadata: ["job_id": id],
            priority: priority
        )
    }

    /// An id for a foreground upload. Its body file goes to the temporary directory all test processes
    /// share, under the id, so two test runs at the same time must not use the same one.
    private func uniqueForegroundId() -> String {
        "front-\(UUID().uuidString)"
    }

    /// Starts `request` in a task of its own, so that a start that has to wait does not block the test.
    private func start(_ request: UploadRequest, on manager: UploadManager) -> RunningCall<Void> {
        let starting = RunningCall { try await manager.startBackground(request) }
        starts.append(starting)
        return starting
    }

    /// Starts `request` and waits until URLSession is loading it.
    private func startAndWait(_ request: UploadRequest, on manager: UploadManager) async throws {
        let starting = start(request, on: manager)
        let id = request.id
        try await waitUntil("\(id) to be sent") { GatedUploadProtocol.isLoading(id) || starting.hasEnded }
        try await starting.value()
        try await waitUntil("\(id) to be sent") { GatedUploadProtocol.isLoading(id) }
    }

    private func assertCancelled(
        _ starting: RunningCall<Void>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await starting.value()
            XCTFail("expected CancellationError", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    private func writeBodyFile(_ id: String) throws {
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try Data("LEFTOVER".utf8).write(to: storeDirectory.appendingPathComponent("\(id).multipart"))
    }

    private func bodyFileExists(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: storeDirectory.appendingPathComponent("\(id).multipart").path)
    }

    /// Job ids of the body files in the storage directory.
    private static func bodyFileIds(in directory: URL) -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return Set(files.filter { $0.pathExtension == "multipart" }.map { $0.deletingPathExtension().lastPathComponent })
    }

    private func bodyFileIds() -> Set<String> {
        Self.bodyFileIds(in: storeDirectory)
    }

    // MARK: Configuration

    func testOneUploadAtATimeIsTheDefault() {
        let config = UploadManagerConfig(storageDirectory: directory)
        XCTAssertEqual(config.maximumConcurrentUploads, 1)
        XCTAssertEqual(config.uploadSlotCount, 1)
        XCTAssertEqual(UploadManagerConfig(storageDirectory: directory, maximumConcurrentUploads: 6).uploadSlotCount, 6)
        XCTAssertEqual(UploadManagerConfig(storageDirectory: directory, maximumConcurrentUploads: 0).uploadSlotCount, 1)
        XCTAssertEqual(UploadManagerConfig(storageDirectory: directory, maximumConcurrentUploads: -4).uploadSlotCount, 1)
        // A start that waits for a slot looks again every 250 ms.
        XCTAssertEqual(UploadManager.defaultSlotPollInterval, 250_000_000)
    }

    func testBackgroundSessionAllowsAConnectionPerSlot() {
        let systemDefault = URLSessionConfiguration.background(withIdentifier: "simorgh.tests.default")
            .httpMaximumConnectionsPerHost
        func configuration(slots: Int) -> URLSessionConfiguration {
            UploadManager.backgroundSessionConfiguration(
                identifier: "simorgh.tests.slots-\(slots)",
                config: UploadManagerConfig(
                    storageDirectory: directory,
                    allowsCellularAccess: false,
                    timeoutIntervalForRequest: 12,
                    backgroundTimeoutIntervalForResource: 34,
                    maximumConcurrentUploads: slots
                )
            )
        }

        XCTAssertEqual(configuration(slots: 1).httpMaximumConnectionsPerHost, systemDefault)
        XCTAssertEqual(configuration(slots: 2).httpMaximumConnectionsPerHost, max(2, systemDefault))
        XCTAssertEqual(configuration(slots: systemDefault + 3).httpMaximumConnectionsPerHost, systemDefault + 3)

        // The rest of the background configuration is what it was with one upload at a time.
        let configured = configuration(slots: 3)
        XCTAssertEqual(configured.identifier, "simorgh.tests.slots-3")
        XCTAssertFalse(configured.isDiscretionary)
        XCTAssertTrue(configured.sessionSendsLaunchEvents)
        XCTAssertFalse(configured.allowsCellularAccess)
        XCTAssertEqual(configured.timeoutIntervalForRequest, 12)
        XCTAssertEqual(configured.timeoutIntervalForResource, 34)
        XCTAssertTrue(configured.waitsForConnectivity)
    }

    func testConcurrentFirstUsesCreateOneBackgroundSession() async {
        let manager = makeManager()
        let sessions = await withTaskGroup(of: ObjectIdentifier?.self) { group -> Set<ObjectIdentifier?> in
            for _ in 0..<32 {
                group.addTask { manager.backgroundSession.map { ObjectIdentifier($0) } }
            }
            var all: Set<ObjectIdentifier?> = []
            for await session in group { all.insert(session) }
            return all
        }
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNotNil(sessions.first ?? nil)
    }

    // MARK: Upload slots

    func testWithOneSlotASecondBackgroundStartWaitsForTheFirst() async throws {
        let manager = makeManager()
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }

        try await startAndWait(makeUpload("a"), on: manager)

        let second = start(try makeUpload("b"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertFalse(GatedUploadProtocol.isLoading("b"))
        XCTAssertNil(manager.job(id: "b"), "no job is stored while the start waits")
        XCTAssertTrue(bodyFileExists("b"), "the body is written before the wait")
        let liveWhileWaiting = await manager.liveTaskStates().map(\.id)
        XCTAssertEqual(liveWhileWaiting, ["a"])
        XCTAssertTrue(box.results.isEmpty)

        GatedUploadProtocol.finish("a")
        try await waitUntil("b to take the slot") { GatedUploadProtocol.isLoading("b") && box.results.count == 1 }
        try await second.value()
        XCTAssertEqual(box.results.map(\.id), ["a"])

        GatedUploadProtocol.finish("b")
        try await waitUntil("both results") { box.results.count == 2 }
        XCTAssertTrue(box.results.allSatisfy(\.isSuccess))
        XCTAssertTrue(manager.pendingJobs().isEmpty)
        XCTAssertTrue(bodyFileIds().isEmpty)
    }

    func testWithThreeSlotsThreeUploadsStartAtOnceAndTheFourthWaits() async throws {
        let manager = makeManager(slots: 3)
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }

        let startingUploads = try ["a", "b", "c"].map { start(try makeUpload($0), on: manager) }
        try await waitUntil("three uploads in flight at once") {
            GatedUploadProtocol.loadingNames() == ["a", "b", "c"]
        }
        for starting in startingUploads { try await starting.value() }
        let live = await manager.liveTaskStates()
        XCTAssertEqual(Set(live.map(\.id)), ["a", "b", "c"])
        XCTAssertTrue(live.allSatisfy { $0.state == .running })
        XCTAssertEqual(Set(manager.pendingJobs().map(\.id)), ["a", "b", "c"])
        XCTAssertTrue(box.results.isEmpty, "none of them had to finish for the others to start")

        let fourth = start(try makeUpload("d"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertEqual(GatedUploadProtocol.loadingNames(), ["a", "b", "c"])
        XCTAssertNil(manager.job(id: "d"))
        let liveWhileWaiting = await manager.liveTaskStates()
        XCTAssertEqual(liveWhileWaiting.count, 3)

        GatedUploadProtocol.finish("b")
        try await waitUntil("d to take the free slot") { GatedUploadProtocol.loadingNames() == ["a", "c", "d"] }
        try await fourth.value()

        for id in ["a", "c", "d"] { GatedUploadProtocol.finish(id) }
        try await waitUntil("four results") { box.results.count == 4 }
        XCTAssertTrue(box.results.allSatisfy(\.isSuccess))
        XCTAssertTrue(bodyFileIds().isEmpty)
    }

    func testCancellingAWaitingStartLeavesTheSlotsAsTheyWere() async throws {
        let manager = makeManager(slots: 2)
        try await startAndWait(makeUpload("a"), on: manager)
        try await startAndWait(makeUpload("b"), on: manager)

        let cancelled = start(try makeUpload("c"), on: manager)
        try await waitUntil("c to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("c")
        }
        try await Task.sleep(nanoseconds: Self.settleTime)
        cancelled.cancel()
        await assertCancelled(cancelled)
        XCTAssertFalse(bodyFileExists("c"))
        XCTAssertNil(manager.job(id: "c"))

        // Both slots are still held by a and b, and by nothing else.
        let next = start(try makeUpload("d"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertFalse(GatedUploadProtocol.isLoading("d"))
        GatedUploadProtocol.finish("a")
        try await waitUntil("d to take a's slot") { GatedUploadProtocol.loadingNames() == ["b", "d"] }
        try await next.value()

        // Exactly two fit: one more after b, and then no other.
        GatedUploadProtocol.finish("b")
        try await startAndWait(makeUpload("e"), on: manager)
        let extra = start(try makeUpload("f"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertEqual(GatedUploadProtocol.loadingNames(), ["d", "e"])
        GatedUploadProtocol.finish("d")
        try await waitUntil("f to take d's slot") { GatedUploadProtocol.loadingNames() == ["e", "f"] }
        try await extra.value()
    }

    func testAStartWhoseIdIsInUseWaitsForThatUpload() async throws {
        let manager = makeManager(slots: 2)
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        let bodyURL = manager.bodyFileURL(forJobId: "same")

        try await startAndWait(makeUpload("same", contents: "FIRST"), on: manager)
        let second = start(try makeUpload("same", contents: "SECOND"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertEqual(try String(contentsOf: bodyURL, encoding: .utf8), "FIRST", "the running upload keeps its body")

        GatedUploadProtocol.finish("same")
        try await waitUntil("the second upload with the id") {
            GatedUploadProtocol.isLoading("same") && box.results.count == 1
        }
        try await second.value()
        XCTAssertEqual(try String(contentsOf: bodyURL, encoding: .utf8), "SECOND")
        XCTAssertNotNil(manager.job(id: "same"))

        GatedUploadProtocol.finish("same")
        try await waitUntil("both results") { box.results.count == 2 }
        XCTAssertTrue(box.results.allSatisfy(\.isSuccess))
        XCTAssertTrue(bodyFileIds().isEmpty)
    }

    func testAForegroundUploadStillRunsAlone() async throws {
        let manager = makeManager(slots: 3)
        try await startAndWait(makeUpload("a"), on: manager)

        let front = uniqueForegroundId()
        let foregroundRequest = try makeUpload(front)
        let foreground = RunningCall { try await manager.uploadForeground(foregroundRequest) }
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertFalse(GatedUploadProtocol.isLoading(front), "it waits for the background upload")

        GatedUploadProtocol.finish("a")
        try await waitUntil("the foreground upload to start") { GatedUploadProtocol.isLoading(front) }

        let background = start(try makeUpload("b"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertFalse(GatedUploadProtocol.isLoading("b"), "a background start waits for the foreground upload")
        XCTAssertNil(manager.job(id: "b"))

        GatedUploadProtocol.finish(front)
        let result = try await foreground.value()
        XCTAssertTrue(result.isSuccess)
        try await waitUntil("b to start") { GatedUploadProtocol.isLoading("b") }
        try await background.value()
    }

    // MARK: Cancel

    func testCancelJobsStopsAStartThatIsStillWaitingForASlot() async throws {
        let manager = makeManager()
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        try await startAndWait(makeUpload("a"), on: manager)

        let waiting = start(try makeUpload("b"), on: manager)
        try await waitUntil("b to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("b")
        }
        let cancelled = await manager.cancelJobs { $0["job_id"] == "b" }
        XCTAssertEqual(cancelled, ["b"])
        await assertCancelled(waiting)
        XCTAssertFalse(bodyFileExists("b"))
        XCTAssertNil(manager.job(id: "b"))
        XCTAssertTrue(GatedUploadProtocol.isLoading("a"), "the running upload is left alone")

        // The slot goes to the next start, and the cancelled id can be used again.
        GatedUploadProtocol.finish("a")
        try await startAndWait(makeUpload("b"), on: manager)
        XCTAssertEqual(box.results.map(\.id), ["a"], "the cancelled start reports no result")
    }

    func testCancelJobsReplacesARunningUploadAndFreesItsSlot() async throws {
        let manager = makeManager(slots: 2)
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        try await startAndWait(makeUpload("a"), on: manager)
        try await startAndWait(makeUpload("b"), on: manager)

        let cancelled = await manager.cancelJobs { $0["job_id"] == "a" }
        XCTAssertEqual(cancelled, ["a"])
        try await waitUntil("a's job and body to go") { [storeDirectory] in
            manager.job(id: "a") == nil && !Self.bodyFileIds(in: storeDirectory).contains("a")
        }

        // The replacement takes a's slot, and the two slots are full again.
        try await startAndWait(makeUpload("c"), on: manager)
        let extra = start(try makeUpload("d"), on: manager)
        try await Task.sleep(nanoseconds: Self.settleTime)
        XCTAssertEqual(GatedUploadProtocol.loadingNames(), ["b", "c"])

        for id in ["b", "c"] { GatedUploadProtocol.finish(id) }
        try await waitUntil("d to start") { GatedUploadProtocol.isLoading("d") }
        try await extra.value()
        GatedUploadProtocol.finish("d")
        try await waitUntil("three results") { box.results.count == 3 }
        XCTAssertEqual(Set(box.results.map(\.id)), ["b", "c", "d"], "the replaced job reports no result")
        XCTAssertEqual(Set(manager.unacknowledgedResults().map(\.id)), ["b", "c", "d"])
    }

    func testCancelAllStopsRunningUploadsAndWaitingStarts() async throws {
        let manager = makeManager()
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        try await startAndWait(makeUpload("a"), on: manager)
        let waiting = start(try makeUpload("b"), on: manager)
        try await waitUntil("b to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("b")
        }

        manager.cancelAll()

        await assertCancelled(waiting)
        try await waitUntil("a's cancellation to be reported") { box.results.count == 1 }
        let result = try XCTUnwrap(box.results.first)
        XCTAssertEqual(result.id, "a")
        guard case .transport = result.failure else {
            return XCTFail("expected a transport failure, got \(String(describing: result.failure))")
        }
        XCTAssertTrue(manager.pendingJobs().isEmpty)
        XCTAssertTrue(bodyFileIds().isEmpty)

        // Nothing is left holding the slot.
        try await startAndWait(makeUpload("c"), on: manager)
        XCTAssertEqual(box.results.map(\.id), ["a"])
    }

    func testAbandonStopsAStartThatIsStillWaitingForASlot() async throws {
        let manager = makeManager()
        try await startAndWait(makeUpload("a"), on: manager)
        let waiting = start(try makeUpload("b"), on: manager)
        try await waitUntil("b to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("b")
        }

        manager.abandon(id: "b")

        await assertCancelled(waiting)
        XCTAssertFalse(bodyFileExists("b"))
        XCTAssertNil(manager.job(id: "b"))
        XCTAssertTrue(GatedUploadProtocol.isLoading("a"))
    }

    func testAbandonStillDropsAJobThatIsNotStarting() throws {
        let manager = makeManager()
        try writeBodyFile("gone")
        FileUploadJobStore(directory: storeDirectory)
            .upsert(UploadJob(id: "gone", metadata: [:], bodyFileName: "gone.multipart"))

        manager.abandon(id: "gone")

        XCTAssertFalse(bodyFileExists("gone"))
        XCTAssertNil(manager.job(id: "gone"))
    }

    func testAStartWhoseBodyFileWasDeletedWhileItWaitedDoesNotReachURLSession() async throws {
        let manager = makeManager()
        try await startAndWait(makeUpload("a"), on: manager)
        let waiting = start(try makeUpload("b"), on: manager)
        try await waitUntil("b to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("b")
        }

        // A background session raises an exception for an upload task whose file is missing.
        try FileManager.default.removeItem(at: manager.bodyFileURL(forJobId: "b"))
        GatedUploadProtocol.finish("a")

        do {
            try await waiting.value()
            XCTFail("expected invalidRequest")
        } catch {
            XCTAssertEqual(error as? UploadFailure, .invalidRequest)
        }
        XCTAssertNil(manager.job(id: "b"))
        XCTAssertFalse(GatedUploadProtocol.isLoading("b"))

        // The start gave its slot back.
        try await startAndWait(makeUpload("c"), on: manager)
    }

    func testAStartCancelledAfterItGotItsSlotLeavesNothingBehind() async throws {
        let manager = makeManager()
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        let session = try XCTUnwrap(manager.backgroundSession)

        // The start holds its slot and is about to be handed to URLSession when the job is cancelled.
        let request = try makeUpload("a")
        let prepared = try await RunningCall { try await manager.prepareBackgroundStart(request) }.value()
        let cancelled = await manager.cancelJobs { $0["job_id"] == "a" }
        XCTAssertEqual(cancelled, ["a"])
        XCTAssertThrowsError(
            try manager.commitBackgroundStart(
                request, urlRequest: prepared.urlRequest, bodyURL: prepared.bodyURL, session: session
            )
        ) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertNil(manager.job(id: "a"))
        XCTAssertFalse(bodyFileExists("a"))
        XCTAssertFalse(GatedUploadProtocol.isLoading("a"))

        // Its slot is free again, and the task that was made for it reports nothing.
        try await startAndWait(makeUpload("b"), on: manager)
        GatedUploadProtocol.finish("b")
        try await waitUntil("b's result") { box.results.contains { $0.id == "b" } }
        XCTAssertEqual(box.results.map(\.id), ["b"])
        XCTAssertEqual(manager.unacknowledgedResults().map(\.id), ["b"])
    }

    // MARK: Priority

    func testResolvedPriorityIsClampedToTheTaskPriorityRange() throws {
        XCTAssertNil(try makeUpload("none").resolvedPriority)
        XCTAssertEqual(try makeUpload("high", priority: URLSessionTask.highPriority).resolvedPriority, 0.75)
        XCTAssertEqual(try makeUpload("top", priority: 1).resolvedPriority, 1)
        XCTAssertEqual(try makeUpload("bottom", priority: 0).resolvedPriority, 0)
        XCTAssertEqual(try makeUpload("over", priority: 7).resolvedPriority, 1)
        XCTAssertEqual(try makeUpload("under", priority: -3).resolvedPriority, 0)
        XCTAssertNil(try makeUpload("nan", priority: .nan).resolvedPriority)
    }

    func testPriorityIsSetOnTheBackgroundTask() async throws {
        let manager = makeManager(slots: 4)
        try await startAndWait(makeUpload("top", priority: 1), on: manager)
        try await startAndWait(makeUpload("high", priority: URLSessionTask.highPriority), on: manager)
        try await startAndWait(makeUpload("over", priority: 7), on: manager)
        try await startAndWait(makeUpload("none"), on: manager)

        let states = await manager.liveTaskStates()
        let priorities = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0.priority) })
        XCTAssertEqual(priorities, ["top": 1, "high": 0.75, "over": 1, "none": URLSessionTask.defaultPriority])
        // What the task had when URLSession began to load it: the priority is set before the task runs.
        XCTAssertEqual(GatedUploadProtocol.priority(of: "top"), 1)
        XCTAssertEqual(GatedUploadProtocol.priority(of: "high"), 0.75)
        XCTAssertEqual(GatedUploadProtocol.priority(of: "none"), URLSessionTask.defaultPriority)
    }

    func testPriorityIsSetOnTheForegroundTask() async throws {
        let manager = makeManager()
        let front = uniqueForegroundId()
        let request = try makeUpload(front, priority: URLSessionTask.highPriority)
        let upload = RunningCall { try await manager.uploadForeground(request) }
        try await waitUntil("the foreground upload to start") { GatedUploadProtocol.isLoading(front) }
        XCTAssertEqual(GatedUploadProtocol.priority(of: front), 0.75)
        GatedUploadProtocol.finish(front)
        let result = try await upload.value()
        XCTAssertTrue(result.isSuccess)
    }

    // MARK: Body files

    func testAJobIdWithAPathSeparatorIsRejected() async throws {
        let manager = makeManager()
        var request = try makeUpload("inside")
        request = UploadRequest(id: "../escape", urlRequest: request.urlRequest, rawBody: request.rawBody)
        let outside = directory.appendingPathComponent("escape.multipart")

        do {
            try await manager.startBackground(request)
            XCTFail("expected invalidRequest")
        } catch {
            XCTAssertEqual(error as? UploadFailure, .invalidRequest)
        }
        do {
            _ = try await manager.uploadForeground(request)
            XCTFail("expected invalidRequest")
        } catch {
            XCTAssertEqual(error as? UploadFailure, .invalidRequest)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))

        // A stored id of that kind does not let `abandon` reach outside the storage directory either.
        try Data("KEEP".utf8).write(to: outside)
        manager.abandon(id: "../escape")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testOrphanBodyFilesAreRemovedAndOwnedOnesAreKept() async throws {
        let manager = makeManager()
        try await startAndWait(makeUpload("running"), on: manager)
        let waiting = start(try makeUpload("waiting"), on: manager)
        try await waitUntil("the waiting start to write its body") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory).contains("waiting")
        }
        // Lets the check that ran when the session was created finish before the leftovers are made.
        await manager.removeOrphanBodyFiles()

        try writeBodyFile("orphan-1")
        try writeBodyFile("orphan-2")
        try writeBodyFile("kept-by-caller")
        // A job stored by an earlier run whose task is gone: the app decides about it (`abandon`).
        try writeBodyFile("stored")
        FileUploadJobStore(directory: storeDirectory)
            .upsert(UploadJob(id: "stored", metadata: [:], bodyFileName: "stored.multipart"))
        let notes = storeDirectory.appendingPathComponent("notes.txt")
        try Data("not a body file".utf8).write(to: notes)
        let folder = storeDirectory.appendingPathComponent("folder.multipart", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let removed = await manager.removeOrphanBodyFiles(keeping: ["kept-by-caller"])

        XCTAssertEqual(removed, ["orphan-1", "orphan-2"])
        XCTAssertEqual(bodyFileIds(), ["running", "waiting", "stored", "kept-by-caller", "folder"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path))
        XCTAssertEqual(Set(manager.pendingJobs().map(\.id)), ["running", "stored"])

        let removedLater = await manager.removeOrphanBodyFiles()
        XCTAssertEqual(removedLater, ["kept-by-caller"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "only files are removed")

        waiting.cancel()
        await assertCancelled(waiting)
    }

    func testBodyFilesLeftByAnEarlierRunAreRemovedWhenTheSessionIsAttached() async throws {
        // What a start leaves when the app is terminated while it waits for a slot: a body file, no job
        // and no task.
        try writeBodyFile("left-1")
        try writeBodyFile("left-2")
        try writeBodyFile("stored")
        FileUploadJobStore(directory: storeDirectory)
            .upsert(UploadJob(id: "stored", metadata: [:], bodyFileName: "stored.multipart"))
        let manager = makeManager()

        manager.reattachBackgroundSession()
        try await waitUntil("the leftover body files to go") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory) == ["stored"]
        }

        // And again whenever the session is re-attached.
        try writeBodyFile("left-3")
        manager.reattachBackgroundSession()
        try await waitUntil("the later leftover to go") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory) == ["stored"]
        }
    }

    func testTheFirstUseOfTheBackgroundSessionRemovesLeftoverBodyFiles() async throws {
        try writeBodyFile("left")
        let manager = makeManager()

        try await startAndWait(makeUpload("a"), on: manager)

        try await waitUntil("the leftover body file to go") { [storeDirectory] in
            Self.bodyFileIds(in: storeDirectory) == ["a"]
        }
    }

    // MARK: Task states

    func testLiveTaskStatesReportTheBytesOfARunningUpload() async throws {
        let server = try LoopbackUploadServer()
        let port: UInt16
        do {
            port = try await server.start()
        } catch {
            throw XCTSkip("no loopback listener in this environment: \(error)")
        }
        defer { server.stop() }

        let manager = makeManager(gated: false)
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        let size = Int64(payload.count)
        let file = directory.appendingPathComponent("clip.mp4")
        try payload.write(to: file)
        var put = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/clips/bytes")!)
        put.httpMethod = "PUT"
        let request = UploadRequest(
            id: "bytes",
            urlRequest: put,
            rawBody: UploadRawBody(fileURL: file, contentType: "video/mp4"),
            priority: URLSessionTask.highPriority
        )

        let starting = start(request, on: manager)
        // The server reads the whole body and holds its answer, so the task stays live with all bytes sent.
        // A real connection on a simulator that has just booted can take seconds, so these waits are long.
        try await waitUntil("the whole body to be sent", timeout: 60) {
            await manager.liveTaskStates().first?.countOfBytesSent == size
        }
        try await waitUntil("the server to read the whole body", timeout: 60) {
            server.bodyBytesReceived == payload.count
        }
        try await starting.value()
        let states = await manager.liveTaskStates()
        XCTAssertEqual(states, [
            UploadTaskState(
                id: "bytes",
                state: .running,
                countOfBytesSent: size,
                countOfBytesExpectedToSend: size,
                isWaitingForConnectivity: false,
                priority: 0.75
            )
        ])
        XCTAssertEqual(states.first?.stateName, "running")
        let sent = await manager.bytesSent(id: "bytes")
        XCTAssertEqual(sent?.sent, size)
        XCTAssertEqual(sent?.expected, size)

        server.respond()
        try await waitUntil("the result", timeout: 60) { box.results.count == 1 }
        let result = try XCTUnwrap(box.results.first)
        XCTAssertTrue(result.isSuccess, "\(String(describing: result.failure))")
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.bytesSent, size)
        XCTAssertEqual(result.bytesExpected, size)
        let statesAfter = await manager.liveTaskStates()
        XCTAssertTrue(statesAfter.isEmpty)
    }

    func testLiveTaskStatesShowATaskWaitingForConnectivity() async throws {
        let manager = makeManager()
        try await startAndWait(makeUpload("a"), on: manager)
        let session = try XCTUnwrap(manager.backgroundSession)
        let tasks = await session.allTasks
        let task = try XCTUnwrap(tasks.first { $0.taskDescription == "a" })

        var states = await manager.liveTaskStates()
        XCTAssertEqual(states.map(\.isWaitingForConnectivity), [false])

        manager.urlSession(session, taskIsWaitingForConnectivity: task)
        states = await manager.liveTaskStates()
        XCTAssertEqual(states.map(\.isWaitingForConnectivity), [true])

        // Bytes on the wire mean the task has its connection again.
        manager.urlSession(session, task: task, didSendBodyData: 4, totalBytesSent: 4, totalBytesExpectedToSend: 11)
        states = await manager.liveTaskStates()
        XCTAssertEqual(states.map(\.isWaitingForConnectivity), [false])
    }

    func testLiveTaskStatesAreEmptyWithoutABackgroundSession() async {
        let manager = UploadManager(config: UploadManagerConfig(storageDirectory: storeDirectory))
        let states = await manager.liveTaskStates()
        XCTAssertTrue(states.isEmpty)
        let removed = await manager.removeOrphanBodyFiles()
        XCTAssertTrue(removed.isEmpty)
    }

    func testTaskStateNames() {
        func name(_ state: URLSessionTask.State) -> String {
            UploadTaskState(
                id: "x", state: state, countOfBytesSent: 0, countOfBytesExpectedToSend: 0, isWaitingForConnectivity: false
            ).stateName
        }
        XCTAssertEqual(name(.running), "running")
        XCTAssertEqual(name(.suspended), "suspended")
        XCTAssertEqual(name(.canceling), "canceling")
        XCTAssertEqual(name(.completed), "completed")
    }
}

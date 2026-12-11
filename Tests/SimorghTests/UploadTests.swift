import XCTest
@testable import Simorgh

// MARK: - Stub protocol

final class StubUploadProtocol: URLProtocol, @unchecked Sendable {
    struct Captured: Sendable {
        let contentType: String?
        let body: Data
        let method: String?
        let url: URL?
    }

    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var responseBody = Data()
    nonisolated(unsafe) static var captured: [Captured] = []
    private static let lock = NSLock()

    static func reset(status: Int = 200, body: Data = Data()) {
        lock.lock()
        self.status = status
        responseBody = body
        captured = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { buffer.deallocate(); stream.close() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: 65_536)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
        } else if let data = request.httpBody {
            body = data
        }
        Self.lock.lock()
        Self.captured.append(
            Captured(
                contentType: request.value(forHTTPHeaderField: "Content-Type"),
                body: body,
                method: request.httpMethod,
                url: request.url
            )
        )
        let status = Self.status
        let responseBody = Self.responseBody
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !responseBody.isEmpty {
            client?.urlProtocol(self, didLoad: responseBody)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Never answers, so an upload stays in flight (and keeps the upload slot) until it is cancelled.
final class HangingUploadProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var onStart: (@Sendable () -> Void)?
    private static let lock = NSLock()

    static func setOnStart(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        onStart = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.onStart
        Self.lock.unlock()
        handler?()
    }

    override func stopLoading() {}
}

/// Collects the results a finish handler receives.
final class UploadResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [UploadResult] = []

    func append(_ result: UploadResult) {
        lock.lock()
        stored.append(result)
        lock.unlock()
    }

    var results: [UploadResult] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

// MARK: - Tests

final class UploadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("simorgh-upload-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StubUploadProtocol.reset()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeFile(_ name: String, contents: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private var storeDirectory: URL {
        directory.appendingPathComponent("store", isDirectory: true)
    }

    private func makeManager(protocolClass: AnyClass = StubUploadProtocol.self) -> UploadManager {
        UploadManager(config: UploadManagerConfig(
            storageDirectory: storeDirectory,
            foregroundProtocolClasses: [protocolClass]
        ))
    }

    private func makeRequest(
        file: URL,
        id: String = UUID().uuidString,
        acceptsEmptyResponseBody: Bool? = nil
    ) -> UploadRequest {
        var url = URLRequest(url: URL(string: "https://upload.test/api/files")!)
        url.httpMethod = "POST"
        url.setValue("Bearer token", forHTTPHeaderField: "Authorization")
        return UploadRequest(
            id: id,
            urlRequest: url,
            textParts: [UploadTextPart(name: "checksum", value: "abc123")],
            fileParts: [UploadFilePart(name: "file", fileURL: file, fileName: "day.zip", mimeType: "application/zip")],
            metadata: ["date": "2026-10-12"],
            acceptsEmptyResponseBody: acceptsEmptyResponseBody
        )
    }

    /// A raw-body `PUT`, the shape of an upload to an S3 presigned URL.
    private func makeRawRequest(
        file: URL,
        id: String = UUID().uuidString,
        acceptsEmptyResponseBody: Bool? = nil
    ) -> UploadRequest {
        var url = URLRequest(url: URL(string: "https://bucket.test/clips/clip.mp4")!)
        url.httpMethod = "PUT"
        return UploadRequest(
            id: id,
            urlRequest: url,
            rawBody: UploadRawBody(fileURL: file, contentType: "video/mp4"),
            metadata: ["clip": "clip.mp4"],
            acceptsEmptyResponseBody: acceptsEmptyResponseBody
        )
    }

    // MARK: Multipart writer

    func testWriterStreamsTextAndFileParts() throws {
        let file = try makeFile("payload.bin", contents: "FILE-CONTENT")
        let destination = directory.appendingPathComponent("body.multipart")
        let boundary = try MultipartFileBodyWriter.write(
            textParts: [UploadTextPart(name: "type", value: "SENSOR_DATA")],
            fileParts: [UploadFilePart(name: "file", fileURL: file, fileName: "a.zip", mimeType: "application/zip")],
            to: destination
        )
        let body = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(boundary.hasPrefix("Boundary-"))
        XCTAssertTrue(body.contains("name=\"type\"\r\n\r\nSENSOR_DATA\r\n"))
        XCTAssertTrue(body.contains("name=\"file\"; filename=\"a.zip\""))
        XCTAssertTrue(body.contains("Content-Type: application/zip\r\n\r\nFILE-CONTENT\r\n"))
        XCTAssertTrue(body.hasSuffix("--\(boundary)--\r\n"))
    }

    func testWriterReplacesAnExistingBodyFile() throws {
        let destination = directory.appendingPathComponent("body.multipart")
        try Data("old".utf8).write(to: destination)
        try MultipartFileBodyWriter.write(textParts: [], fileParts: [], to: destination)
        let body = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertFalse(body.contains("old"))
    }

    // MARK: Completion rules

    func testCompletionRules() {
        let body = Data("{}".utf8)
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: body, bytesSent: 10, bytesExpected: 10),
            .success(responseBody: body)
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: true, transportDescription: "timed out", httpStatusCode: nil, responseBody: nil, bytesSent: 0, bytesExpected: 10),
            .failure(.transport("timed out"))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: body, bytesSent: 4, bytesExpected: 10),
            .failure(.incompleteSend(sent: 4, expected: 10))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 500, responseBody: body, bytesSent: 10, bytesExpected: 10),
            .failure(.httpStatus(500))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: Data(), bytesSent: 10, bytesExpected: 10),
            .failure(.missingResponse)
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: nil, responseBody: body, bytesSent: 10, bytesExpected: 10),
            .failure(.missingResponse)
        )
    }

    // MARK: Stores

    func testFileJobStoreRoundTrip() {
        let store = FileUploadJobStore(directory: directory)
        store.upsert(UploadJob(id: "a", metadata: ["k": "v"], bodyFileName: "a.multipart"))
        store.upsert(UploadJob(id: "b", metadata: [:], bodyFileName: nil))
        store.upsert(UploadJob(id: "a", metadata: ["k": "v2"], bodyFileName: "a.multipart"))
        XCTAssertEqual(Set(store.loadJobs().map(\.id)), ["a", "b"])
        XCTAssertEqual(store.loadJobs().first { $0.id == "a" }?.metadata["k"], "v2")
        store.remove(id: "a")
        XCTAssertEqual(store.loadJobs().map(\.id), ["b"])
    }

    func testFileResultStoreKeepsFailuresAndBodies() {
        let store = FileUploadResultStore(directory: directory)
        let result = PersistedUploadResult(
            id: "x", metadata: ["date": "d"], statusCode: 500, responseBody: Data("boom".utf8),
            bytesSent: 5, bytesExpected: 9, failure: .httpStatus(500)
        )
        store.save(result)
        XCTAssertEqual(store.loadAll(), [result])
        store.remove(id: "x")
        XCTAssertTrue(store.loadAll().isEmpty)
    }

    // MARK: Manager (foreground session)

    func testForegroundUploadSendsMultipartFromFileAndReturnsResponse() async throws {
        StubUploadProtocol.reset(status: 202, body: Data("{\"ok\":true}".utf8))
        let file = try makeFile("day.zip", contents: "ZIP-BYTES")
        let manager = makeManager()

        let result = try await manager.uploadForeground(makeRequest(file: file))

        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.statusCode, 202)
        XCTAssertEqual(result.responseBody, Data("{\"ok\":true}".utf8))
        XCTAssertEqual(result.metadata["date"], "2026-10-12")

        let captured = try XCTUnwrap(StubUploadProtocol.captured.first)
        XCTAssertEqual(captured.method, "POST")
        XCTAssertEqual(captured.url?.path, "/api/files")
        XCTAssertTrue(captured.contentType?.hasPrefix("multipart/form-data; boundary=Boundary-") == true)
        let body = String(decoding: captured.body, as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"checksum\"\r\n\r\nabc123"))
        XCTAssertTrue(body.contains("filename=\"day.zip\""))
        XCTAssertTrue(body.contains("ZIP-BYTES"))
    }

    func testForegroundUploadReportsHTTPFailureWithBody() async throws {
        StubUploadProtocol.reset(status: 500, body: Data("server error".utf8))
        let file = try makeFile("day.zip", contents: "Z")
        let result = try await makeManager().uploadForeground(makeRequest(file: file))

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.failure, .httpStatus(500))
        XCTAssertEqual(result.responseBody, Data("server error".utf8))
    }

    func testForegroundUploadWithEmptySuccessBodyIsAFailure() async throws {
        StubUploadProtocol.reset(status: 200, body: Data())
        let file = try makeFile("day.zip", contents: "Z")
        let result = try await makeManager().uploadForeground(makeRequest(file: file))
        XCTAssertEqual(result.failure, .missingResponse)
    }

    func testSecondForegroundUploadWaitsForTheFirst() async throws {
        StubUploadProtocol.reset(status: 200, body: Data("{}".utf8))
        let file = try makeFile("day.zip", contents: "Z")
        let manager = makeManager()
        let firstRequest = makeRequest(file: file, id: "first")
        let secondRequest = makeRequest(file: file, id: "second")
        async let first = manager.uploadForeground(firstRequest)
        async let second = manager.uploadForeground(secondRequest)
        let results = try await [first, second]
        XCTAssertEqual(Set(results.map(\.id)), ["first", "second"])
        XCTAssertTrue(results.allSatisfy(\.isSuccess))
    }

    // MARK: Raw body

    func testCompletionAccepts204WithoutBody() {
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 204, responseBody: nil, bytesSent: 10, bytesExpected: 10),
            .success(responseBody: Data())
        )
    }

    func testRawWriterCopiesWholeFileAtOffsetZero() throws {
        let file = try makeFile("raw.bin", contents: "0123456789")
        let destination = directory.appendingPathComponent("raw.body")
        try RawFileBodyWriter.write(UploadRawBody(fileURL: file), to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "0123456789")
    }

    func testRawWriterWritesTailFromOffset() throws {
        let file = try makeFile("raw.bin", contents: "0123456789")
        let destination = directory.appendingPathComponent("raw.body")
        try Data("stale".utf8).write(to: destination)
        try RawFileBodyWriter.write(UploadRawBody(fileURL: file, offset: 6), to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "6789")
    }

    func testRawWriterWritesSliceWithLength() throws {
        let file = try makeFile("raw.bin", contents: "0123456789")
        let destination = directory.appendingPathComponent("raw.body")
        try RawFileBodyWriter.write(UploadRawBody(fileURL: file, offset: 2, length: 3), to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "234")
    }

    func testRawWriterLengthFromZeroIsAPrefix() throws {
        let file = try makeFile("raw.bin", contents: "0123456789")
        let destination = directory.appendingPathComponent("raw.body")
        try RawFileBodyWriter.write(UploadRawBody(fileURL: file, length: 4), to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "0123")
    }

    func testRawWriterLengthPastEndStopsAtEnd() throws {
        let file = try makeFile("raw.bin", contents: "0123456789")
        let destination = directory.appendingPathComponent("raw.body")
        try RawFileBodyWriter.write(UploadRawBody(fileURL: file, offset: 8, length: 100), to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "89")
    }

    func testRawWriterRejectsOffsetPastEnd() throws {
        let file = try makeFile("raw.bin", contents: "0123")
        let destination = directory.appendingPathComponent("raw.body")
        XCTAssertThrowsError(try RawFileBodyWriter.write(UploadRawBody(fileURL: file, offset: 9), to: destination))
    }

    func testForegroundRawUploadSendsFileTailWithContentType() async throws {
        StubUploadProtocol.reset(status: 204, body: Data())
        let file = try makeFile("day.zip", contents: "ZIP-BYTES")
        var url = URLRequest(url: URL(string: "https://upload.test/tus/files/abc")!)
        url.httpMethod = "PATCH"
        let request = UploadRequest(
            id: "raw",
            urlRequest: url,
            rawBody: UploadRawBody(fileURL: file, offset: 4, contentType: "application/offset+octet-stream")
        )

        let result = try await makeManager().uploadForeground(request)

        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.statusCode, 204)
        let captured = try XCTUnwrap(StubUploadProtocol.captured.first)
        XCTAssertEqual(captured.method, "PATCH")
        XCTAssertEqual(captured.contentType, "application/offset+octet-stream")
        XCTAssertEqual(String(decoding: captured.body, as: UTF8.self), "BYTES")
    }

    func testStartBackgroundWithoutBackgroundSessionThrows() async throws {
        let file = try makeFile("day.zip", contents: "Z")
        do {
            try await makeManager().startBackground(makeRequest(file: file))
            XCTFail("expected invalidRequest")
        } catch let failure as UploadFailure {
            XCTAssertEqual(failure, .invalidRequest)
        }
    }

    // MARK: Empty success body (S3 presigned PUT)

    func testCompletionAcceptsAnEmpty2xxBodyWhenAsked() {
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: Data(), bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .success(responseBody: Data())
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: nil, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .success(responseBody: Data())
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 201, responseBody: nil, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .success(responseBody: Data())
        )
        let body = Data("<ok/>".utf8)
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: body, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .success(responseBody: body)
        )
    }

    func testCompletionRequiresABodyByDefault() {
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: nil, bytesSent: 10, bytesExpected: 10),
            .failure(.missingResponse)
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: Data(), bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: false),
            .failure(.missingResponse)
        )
    }

    func testCompletionAccepts204WhateverTheEmptyBodyRule() {
        for accepts in [false, true] {
            XCTAssertEqual(
                UploadCompletion.evaluate(transportError: false, httpStatusCode: 204, responseBody: nil, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: accepts),
                .success(responseBody: Data())
            )
        }
    }

    func testAcceptingAnEmptyBodyKeepsTheOtherGates() {
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: true, transportDescription: "timed out", httpStatusCode: nil, responseBody: nil, bytesSent: 0, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .failure(.transport("timed out"))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 200, responseBody: nil, bytesSent: 4, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .failure(.incompleteSend(sent: 4, expected: 10))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 403, responseBody: nil, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .failure(.httpStatus(403))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: 500, responseBody: Data("boom".utf8), bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .failure(.httpStatus(500))
        )
        XCTAssertEqual(
            UploadCompletion.evaluate(transportError: false, httpStatusCode: nil, responseBody: nil, bytesSent: 10, bytesExpected: 10, acceptsEmptyResponseBody: true),
            .failure(.missingResponse)
        )
    }

    func testEmptyBodyRuleDefaultsByBodyKindAndCanBeOverridden() throws {
        let file = try makeFile("clip.mp4", contents: "VIDEO")
        XCTAssertTrue(makeRawRequest(file: file).resolvedAcceptsEmptyResponseBody)
        XCTAssertFalse(makeRequest(file: file).resolvedAcceptsEmptyResponseBody)
        XCTAssertFalse(makeRawRequest(file: file, acceptsEmptyResponseBody: false).resolvedAcceptsEmptyResponseBody)
        XCTAssertTrue(makeRequest(file: file, acceptsEmptyResponseBody: true).resolvedAcceptsEmptyResponseBody)
    }

    func testForegroundRawUploadWithEmpty200BodySucceeds() async throws {
        StubUploadProtocol.reset(status: 200, body: Data())
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")

        let result = try await makeManager().uploadForeground(makeRawRequest(file: file))

        XCTAssertTrue(result.isSuccess)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.metadata["clip"], "clip.mp4")
        let captured = try XCTUnwrap(StubUploadProtocol.captured.first)
        XCTAssertEqual(captured.method, "PUT")
        XCTAssertEqual(captured.contentType, "video/mp4")
        XCTAssertEqual(String(decoding: captured.body, as: UTF8.self), "VIDEO-BYTES")
    }

    func testForegroundRawUploadCanRequireAResponseBody() async throws {
        StubUploadProtocol.reset(status: 200, body: Data())
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")
        let request = makeRawRequest(file: file, acceptsEmptyResponseBody: false)
        let result = try await makeManager().uploadForeground(request)
        XCTAssertEqual(result.failure, .missingResponse)
    }

    func testForegroundMultipartUploadCanAcceptAnEmpty200Body() async throws {
        StubUploadProtocol.reset(status: 200, body: Data())
        let file = try makeFile("day.zip", contents: "Z")
        let request = makeRequest(file: file, acceptsEmptyResponseBody: true)
        let result = try await makeManager().uploadForeground(request)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.statusCode, 200)
    }

    func testForegroundRawUploadStillFailsOnAnHTTPError() async throws {
        let errorBody = Data("<Error><Code>AccessDenied</Code></Error>".utf8)
        StubUploadProtocol.reset(status: 403, body: errorBody)
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")
        let result = try await makeManager().uploadForeground(makeRawRequest(file: file))
        XCTAssertEqual(result.failure, .httpStatus(403))
        XCTAssertEqual(result.responseBody, errorBody)
    }

    // MARK: Empty success body after a relaunch (persisted job)

    func testJobKeepsTheRequestsEmptyBodyRuleThroughTheStore() throws {
        let file = try makeFile("clip.mp4", contents: "VIDEO")
        let store = FileUploadJobStore(directory: storeDirectory)
        store.upsert(UploadJob(request: makeRawRequest(file: file, id: "raw"), bodyFileName: "raw.multipart"))
        store.upsert(UploadJob(request: makeRequest(file: file, id: "multipart"), bodyFileName: "multipart.multipart"))
        store.upsert(UploadJob(request: makeRequest(file: file, id: "opted-in", acceptsEmptyResponseBody: true), bodyFileName: nil))

        let reloaded = FileUploadJobStore(directory: storeDirectory).loadJobs()
        XCTAssertEqual(reloaded.first { $0.id == "raw" }?.acceptsEmptyResponseBody, true)
        XCTAssertEqual(reloaded.first { $0.id == "raw" }?.metadata, ["clip": "clip.mp4"])
        XCTAssertEqual(reloaded.first { $0.id == "multipart" }?.acceptsEmptyResponseBody, false)
        XCTAssertEqual(reloaded.first { $0.id == "opted-in" }?.acceptsEmptyResponseBody, true)
    }

    /// `upload-jobs.json` as 3.0.0 wrote it, before `acceptsEmptyResponseBody` existed.
    private func writeJobsFileFrom300() throws {
        let json = """
        [
          {"id":"old","metadata":{"date":"2026-10-12"},"bodyFileName":"old.multipart","createdAt":"2026-11-23T10:00:00Z"},
          {"id":"old-foreground","metadata":{},"createdAt":"2026-11-23T10:05:00Z"}
        ]
        """
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: storeDirectory.appendingPathComponent("upload-jobs.json"))
    }

    func testJobsStoredBy300StillDecode() throws {
        try writeJobsFileFrom300()
        let jobs = FileUploadJobStore(directory: storeDirectory).loadJobs()

        XCTAssertEqual(jobs.map(\.id), ["old", "old-foreground"])
        let old = try XCTUnwrap(jobs.first)
        XCTAssertEqual(old.metadata, ["date": "2026-10-12"])
        XCTAssertEqual(old.bodyFileName, "old.multipart")
        XCTAssertEqual(old.createdAt, ISO8601DateFormatter().date(from: "2026-11-23T10:00:00Z"))
        XCTAssertNil(old.acceptsEmptyResponseBody)
        XCTAssertNil(jobs.last?.bodyFileName)
    }

    /// `upload-jobs.json` as 3.0.1 wrote it. 3.1.0 adds nothing to a stored job.
    func testJobsStoredBy301StillDecode() throws {
        let json = """
        [
          {"id":"clip","metadata":{"clip":"clip.mp4"},"bodyFileName":"clip.multipart","createdAt":"2026-12-11T09:30:00Z","acceptsEmptyResponseBody":true},
          {"id":"day","metadata":{},"bodyFileName":"day.multipart","createdAt":"2026-12-11T09:31:00Z","acceptsEmptyResponseBody":false}
        ]
        """
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: storeDirectory.appendingPathComponent("upload-jobs.json"))

        let jobs = FileUploadJobStore(directory: storeDirectory).loadJobs()

        XCTAssertEqual(jobs, [
            UploadJob(
                id: "clip",
                metadata: ["clip": "clip.mp4"],
                bodyFileName: "clip.multipart",
                createdAt: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T09:30:00Z")),
                acceptsEmptyResponseBody: true
            ),
            UploadJob(
                id: "day",
                metadata: [:],
                bodyFileName: "day.multipart",
                createdAt: try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T09:31:00Z")),
                acceptsEmptyResponseBody: false
            )
        ])

        // A job a request with a priority is stored as has the same shape, so 3.0.1 can read it back.
        let file = try makeFile("clip.mp4", contents: "VIDEO")
        var request = makeRawRequest(file: file, id: "new")
        request.priority = URLSessionTask.highPriority
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let stored = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(UploadJob(request: request, bodyFileName: "new.multipart")))
                as? [String: Any]
        )
        XCTAssertEqual(Set(stored.keys), ["id", "metadata", "bodyFileName", "createdAt", "acceptsEmptyResponseBody"])
    }

    func testBackgroundRawUploadFinishedAfterRelaunchSucceedsOnEmpty200() throws {
        // First launch: the job is stored when the transfer starts.
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")
        FileUploadJobStore(directory: storeDirectory)
            .upsert(UploadJob(request: makeRawRequest(file: file, id: "clip"), bodyFileName: "clip.multipart"))

        // Relaunch: a new manager on the same storage gets the task's completion.
        let manager = makeManager()
        let box = UploadResultBox()
        manager.setFinishHandler { box.append($0) }
        manager.completeBackground(id: "clip", statusCode: 200, responseBody: nil, bytesSent: 11, bytesExpected: 11, error: nil)

        let result = try XCTUnwrap(box.results.first)
        XCTAssertEqual(box.results.count, 1)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.metadata["clip"], "clip.mp4")
        XCTAssertTrue(manager.pendingJobs().isEmpty)
        let stored = manager.unacknowledgedResults()
        XCTAssertEqual(stored.map(\.id), ["clip"])
        XCTAssertEqual(stored.first?.isSuccess, true)
    }

    func testBackgroundMultipartUploadStillNeedsAResponseBody() throws {
        let file = try makeFile("day.zip", contents: "Z")
        FileUploadJobStore(directory: storeDirectory)
            .upsert(UploadJob(request: makeRequest(file: file, id: "day"), bodyFileName: "day.multipart"))

        let manager = makeManager()
        manager.completeBackground(id: "day", statusCode: 200, responseBody: nil, bytesSent: 9, bytesExpected: 9, error: nil)

        XCTAssertEqual(manager.unacknowledgedResults().first?.failure, .missingResponse)
    }

    func testBackgroundRawUploadKeepsTheFullSendAndStatusGates() throws {
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")
        let store = FileUploadJobStore(directory: storeDirectory)
        store.upsert(UploadJob(request: makeRawRequest(file: file, id: "cut-short"), bodyFileName: nil))
        store.upsert(UploadJob(request: makeRawRequest(file: file, id: "expired"), bodyFileName: nil))

        let manager = makeManager()
        manager.completeBackground(id: "cut-short", statusCode: 200, responseBody: nil, bytesSent: 4, bytesExpected: 11, error: nil)
        manager.completeBackground(id: "expired", statusCode: 403, responseBody: nil, bytesSent: 11, bytesExpected: 11, error: nil)

        let results = manager.unacknowledgedResults()
        XCTAssertEqual(results.first { $0.id == "cut-short" }?.failure, .incompleteSend(sent: 4, expected: 11))
        XCTAssertEqual(results.first { $0.id == "expired" }?.failure, .httpStatus(403))
    }

    func testBackgroundResultForAJobStoredBy300KeepsTheOldRule() throws {
        try writeJobsFileFrom300()
        let manager = makeManager()
        manager.completeBackground(id: "old", statusCode: 200, responseBody: nil, bytesSent: 9, bytesExpected: 9, error: nil)
        manager.completeBackground(id: "old-foreground", statusCode: 200, responseBody: Data("{}".utf8), bytesSent: 9, bytesExpected: 9, error: nil)

        let results = manager.unacknowledgedResults()
        XCTAssertEqual(results.first { $0.id == "old" }?.failure, .missingResponse)
        XCTAssertEqual(results.first { $0.id == "old" }?.metadata, ["date": "2026-10-12"])
        XCTAssertEqual(results.first { $0.id == "old-foreground" }?.isSuccess, true)
        XCTAssertTrue(manager.pendingJobs().isEmpty)
    }

    // MARK: Background start that does not get to run

    func testFailedBackgroundStartLeavesNoBodyFile() async throws {
        let manager = makeManager()
        let missing = directory.appendingPathComponent("gone.zip")
        let request = makeRequest(file: missing, id: "broken")

        do {
            _ = try await manager.prepareBackgroundStart(request)
            XCTFail("expected the body writer to fail")
        } catch {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.bodyFileURL(forJobId: "broken").path))
    }

    /// Queues a background start behind a foreground upload that never finishes, cancels it while it
    /// waits for the upload slot, and returns whether its body file is still there.
    private func bodyFileExistsAfterCancellingAQueuedBackgroundStart(storingJobFirst: Bool) async throws -> Bool {
        let file = try makeFile("clip.mp4", contents: "VIDEO-BYTES")
        let manager = makeManager(protocolClass: HangingUploadProtocol.self)
        let bodyURL = manager.bodyFileURL(forJobId: "queued")
        if storingJobFirst {
            FileUploadJobStore(directory: storeDirectory)
                .upsert(UploadJob(id: "queued", metadata: [:], bodyFileName: bodyURL.lastPathComponent))
        }

        let inFlight = expectation(description: "the foreground upload holds the slot")
        HangingUploadProtocol.setOnStart { inFlight.fulfill() }
        defer { HangingUploadProtocol.setOnStart(nil) }
        let runningRequest = makeRawRequest(file: file, id: "running")
        let running = Task { try await manager.uploadForeground(runningRequest) }
        await fulfillment(of: [inFlight], timeout: 10)

        let queuedRequest = makeRawRequest(file: file, id: "queued")
        let queued = Task { try await manager.prepareBackgroundStart(queuedRequest) }
        var waited = 0
        while !FileManager.default.fileExists(atPath: bodyURL.path), waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: bodyURL.path), "the body is written before the wait")

        queued.cancel()
        do {
            _ = try await queued.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let exists = FileManager.default.fileExists(atPath: bodyURL.path)

        manager.cancelForegroundUploads()
        _ = await running.result
        return exists
    }

    func testCancelledBackgroundStartLeavesNoBodyFile() async throws {
        let exists = try await bodyFileExistsAfterCancellingAQueuedBackgroundStart(storingJobFirst: false)
        XCTAssertFalse(exists)
    }

    func testCancelledBackgroundStartKeepsTheBodyOfAStoredJobWithTheSameId() async throws {
        let exists = try await bodyFileExistsAfterCancellingAQueuedBackgroundStart(storingJobFirst: true)
        XCTAssertTrue(exists)
    }
}

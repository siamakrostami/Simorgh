import Foundation

// MARK: - Request

/// A text field of a multipart upload.
public struct UploadTextPart: Sendable, Equatable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// A file field of a multipart upload. The file is streamed from disk, never loaded into memory.
public struct UploadFilePart: Sendable, Equatable {
    public let name: String
    public let fileURL: URL
    public let fileName: String
    public let mimeType: String

    public init(name: String, fileURL: URL, fileName: String, mimeType: String) {
        self.name = name
        self.fileURL = fileURL
        self.fileName = fileName
        self.mimeType = mimeType
    }
}

/// A raw (non-multipart) request body read from a file, starting at `offset`.
///
/// Used for protocols that send the file bytes as the whole body, such as an S3 presigned `PUT` or a tus
/// `PATCH` (`Content-Type: application/offset+octet-stream`). A non-zero `offset` sends only the tail of
/// the file, which resumes a partially uploaded file. A `length` sends at most that many bytes from
/// `offset`, so a large file can go up in chunks that fit a proxy's request size limit.
public struct UploadRawBody: Sendable, Equatable {
    public let fileURL: URL
    public let offset: Int64
    /// Maximum number of bytes to send from `offset`. `nil` sends everything to the end of the file.
    public let length: Int64?
    /// Sent as the request's `Content-Type`. It replaces a `Content-Type` set on `UploadRequest.urlRequest`.
    public let contentType: String

    public init(
        fileURL: URL,
        offset: Int64 = 0,
        length: Int64? = nil,
        contentType: String = "application/octet-stream"
    ) {
        self.fileURL = fileURL
        self.offset = max(0, offset)
        self.length = length.map { max(0, $0) }
        self.contentType = contentType
    }
}

/// A file-based upload: a multipart body built from parts, or a raw file body.
///
/// The body is written to disk first (`MultipartFileBodyWriter` / `RawFileBodyWriter`) and sent with
/// `uploadTask(with:fromFile:)`. That is the only upload form a background `URLSession` accepts, and
/// it keeps large files out of memory.
public struct UploadRequest: Sendable {
    /// Stable job id. Also used as the task description, so it survives an app relaunch.
    ///
    /// The body file, the job record and the task are all keyed by it, so give every upload attempt its own
    /// id. A start whose id is still in use by another upload of this process waits for that upload.
    public let id: String
    /// URL, method and headers. The body is built from the parts below, or from `rawBody`.
    public var urlRequest: URLRequest
    public var textParts: [UploadTextPart]
    public var fileParts: [UploadFilePart]
    /// When set, the body is these file bytes and `textParts` / `fileParts` are ignored.
    public var rawBody: UploadRawBody?
    /// Free-form values stored with the job (device id, date, checksum, ...) and returned with the result.
    public var metadata: [String: String]
    /// Whether a 2xx response with an empty body counts as a success.
    ///
    /// `nil` (the default) decides by the kind of body: `true` for a `rawBody` upload (an S3 presigned
    /// `PUT` answers `200 OK` with no body), `false` for a multipart upload, where the server is expected
    /// to answer with a body. Set it to override either default. `204 No Content` succeeds in every case.
    public var acceptsEmptyResponseBody: Bool?
    /// The `URLSessionTask.priority` of the transfer, from `0.0` to `1.0`. `nil` (the default) leaves
    /// URLSession's default, `URLSessionTask.defaultPriority` (`0.5`).
    ///
    /// `URLSessionTask.highPriority` is `0.75` and `URLSessionTask.lowPriority` is `0.25`. Any value in the
    /// range is allowed, `1.0` included. A value outside it is clamped, and `.nan` counts as `nil`. The
    /// priority is a hint to the system for ordering this session's transfers, not a guarantee.
    ///
    /// It is set on the task when the upload starts and is not stored with the job: the manager creates a
    /// task once and never again after a relaunch.
    public var priority: Float?

    public init(
        id: String = UUID().uuidString,
        urlRequest: URLRequest,
        textParts: [UploadTextPart] = [],
        fileParts: [UploadFilePart] = [],
        rawBody: UploadRawBody? = nil,
        metadata: [String: String] = [:],
        acceptsEmptyResponseBody: Bool? = nil,
        priority: Float? = nil
    ) {
        self.id = id
        self.urlRequest = urlRequest
        self.textParts = textParts
        self.fileParts = fileParts
        self.rawBody = rawBody
        self.metadata = metadata
        self.acceptsEmptyResponseBody = acceptsEmptyResponseBody
        self.priority = priority
    }

    /// The empty-body rule this request is evaluated with: the explicit value, or the default for its body.
    var resolvedAcceptsEmptyResponseBody: Bool {
        acceptsEmptyResponseBody ?? (rawBody != nil)
    }

    /// The priority to set on the task: `priority` clamped to `0...1`, or `nil` to keep URLSession's default.
    var resolvedPriority: Float? {
        guard let priority, !priority.isNaN else { return nil }
        return min(max(priority, 0), 1)
    }
}

// MARK: - Job

/// A persisted upload job. Lets the manager re-attach to a background transfer after a relaunch.
public struct UploadJob: Codable, Sendable, Equatable {
    public let id: String
    public var metadata: [String: String]
    /// Multipart body file name inside the manager's storage directory, kept until the job finishes.
    public var bodyFileName: String?
    public let createdAt: Date
    /// Whether a 2xx response with an empty body counts as a success for this job. Taken from the request
    /// when the job is created and stored with it, so the same rule applies to a result that arrives after
    /// a relaunch. `nil` in a job stored by 3.0.0 or earlier, and treated as `false`.
    ///
    /// A background result is evaluated with the job the `UploadJobStore` returns, so a custom store has
    /// to keep this value.
    public let acceptsEmptyResponseBody: Bool?

    public init(
        id: String,
        metadata: [String: String],
        bodyFileName: String?,
        createdAt: Date = Date(),
        acceptsEmptyResponseBody: Bool? = nil
    ) {
        self.id = id
        self.metadata = metadata
        self.bodyFileName = bodyFileName
        self.createdAt = createdAt
        self.acceptsEmptyResponseBody = acceptsEmptyResponseBody
    }

    /// The job for `request`, with the request's empty-body rule resolved.
    init(request: UploadRequest, bodyFileName: String?) {
        self.init(
            id: request.id,
            metadata: request.metadata,
            bodyFileName: bodyFileName,
            acceptsEmptyResponseBody: request.resolvedAcceptsEmptyResponseBody
        )
    }
}

// MARK: - Result

/// Why an upload did not count as successful.
public enum UploadFailure: Error, Equatable, Sendable, Codable, LocalizedError {
    /// URLSession reported an error (network, timeout, cancel).
    case transport(String)
    /// No HTTP response, or a success status without a response body on a request that needs one
    /// (see `UploadRequest.acceptsEmptyResponseBody`).
    case missingResponse
    case httpStatus(Int)
    /// The task finished before the whole request body was sent.
    case incompleteSend(sent: Int64, expected: Int64)
    case invalidRequest
    case multipartEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .transport(let description): return description
        case .missingResponse: return "Upload finished without a response body."
        case .httpStatus(let code): return "Upload failed with HTTP status \(code)."
        case .incompleteSend: return "Upload finished before the full request body was sent."
        case .invalidRequest: return "Upload request could not be built."
        case .multipartEncodingFailed: return "Failed to encode the multipart upload body."
        }
    }

    public var logLabel: String {
        switch self {
        case .transport: return "transport"
        case .missingResponse: return "missingResponse"
        case .httpStatus(let code): return "httpStatus=\(code)"
        case .incompleteSend(let sent, let expected): return "incompleteSend sent=\(sent) expected=\(expected)"
        case .invalidRequest: return "invalidRequest"
        case .multipartEncodingFailed: return "multipartEncodingFailed"
        }
    }
}

/// The outcome of one upload.
public struct UploadResult: Sendable {
    public let id: String
    public let metadata: [String: String]
    public let statusCode: Int?
    public let responseBody: Data?
    public let bytesSent: Int64
    public let bytesExpected: Int64
    /// `nil` means success.
    public let failure: UploadFailure?
    /// The raw URLSession error behind a `.transport` failure. Not persisted.
    public let transportError: (any Error)?

    public var isSuccess: Bool { failure == nil }

    public init(
        id: String,
        metadata: [String: String],
        statusCode: Int?,
        responseBody: Data?,
        bytesSent: Int64,
        bytesExpected: Int64,
        failure: UploadFailure?,
        transportError: (any Error)? = nil
    ) {
        self.id = id
        self.metadata = metadata
        self.statusCode = statusCode
        self.responseBody = responseBody
        self.bytesSent = bytesSent
        self.bytesExpected = bytesExpected
        self.failure = failure
        self.transportError = transportError
    }
}

/// Codable form of an `UploadResult`, for stores that keep results until the app acknowledges them.
public struct PersistedUploadResult: Codable, Sendable, Equatable {
    public let id: String
    public let metadata: [String: String]
    public let statusCode: Int?
    public let responseBody: Data?
    public let bytesSent: Int64
    public let bytesExpected: Int64
    public let failure: UploadFailure?

    public init(
        id: String,
        metadata: [String: String],
        statusCode: Int?,
        responseBody: Data?,
        bytesSent: Int64,
        bytesExpected: Int64,
        failure: UploadFailure?
    ) {
        self.id = id
        self.metadata = metadata
        self.statusCode = statusCode
        self.responseBody = responseBody
        self.bytesSent = bytesSent
        self.bytesExpected = bytesExpected
        self.failure = failure
    }

    public init(_ result: UploadResult) {
        self.init(
            id: result.id,
            metadata: result.metadata,
            statusCode: result.statusCode,
            responseBody: result.responseBody,
            bytesSent: result.bytesSent,
            bytesExpected: result.bytesExpected,
            failure: result.failure
        )
    }

    public var result: UploadResult {
        UploadResult(
            id: id,
            metadata: metadata,
            statusCode: statusCode,
            responseBody: responseBody,
            bytesSent: bytesSent,
            bytesExpected: bytesExpected,
            failure: failure
        )
    }
}

// MARK: - Task state

/// A snapshot of one task the background session still has (`UploadManager.liveTaskStates()`).
///
/// For diagnostics: it shows what URLSession is doing with an upload, also one started before a relaunch.
public struct UploadTaskState: Sendable, Equatable {
    /// The job id (the task's `taskDescription`).
    public let id: String
    /// `.running`, `.suspended`, `.canceling` or `.completed`. A running task is not always sending: the
    /// system may hold it back, or it may be waiting for a network.
    public let state: URLSessionTask.State
    /// Body bytes sent so far.
    public let countOfBytesSent: Int64
    /// Body bytes the task has to send. `0` until URLSession knows the size.
    public let countOfBytesExpectedToSend: Int64
    /// Whether URLSession reported the task as waiting for a network connection and it has not sent a byte
    /// or finished since.
    ///
    /// URLSession reports this only for sessions that are not background sessions. A real background
    /// session always waits for connectivity and never calls
    /// `urlSession(_:taskIsWaitingForConnectivity:)`, so for its tasks this stays `false`. There, a
    /// `.running` task whose `countOfBytesSent` does not grow is the sign of a task that is waiting.
    public let isWaitingForConnectivity: Bool
    /// The task's `URLSessionTask.priority` (`UploadRequest.priority`, or `0.5` when none was set).
    public let priority: Float

    public init(
        id: String,
        state: URLSessionTask.State,
        countOfBytesSent: Int64,
        countOfBytesExpectedToSend: Int64,
        isWaitingForConnectivity: Bool,
        priority: Float = URLSessionTask.defaultPriority
    ) {
        self.id = id
        self.state = state
        self.countOfBytesSent = countOfBytesSent
        self.countOfBytesExpectedToSend = countOfBytesExpectedToSend
        self.isWaitingForConnectivity = isWaitingForConnectivity
        self.priority = priority
    }

    /// `state` as a word for logs: `running`, `suspended`, `canceling` or `completed`.
    public var stateName: String {
        switch state {
        case .running: return "running"
        case .suspended: return "suspended"
        case .canceling: return "canceling"
        case .completed: return "completed"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - Config

public struct UploadManagerConfig: Sendable {
    /// Identifier of the background `URLSession`. `nil` disables background uploads.
    public var backgroundSessionIdentifier: String?
    /// Where multipart body files (and the default job/result stores) live. Give every manager its own
    /// directory: a manager removes the body files in it that belong to none of its uploads.
    public var storageDirectory: URL
    public var allowsCellularAccess: Bool
    /// Per-request idle limit (also used for the foreground session).
    public var timeoutIntervalForRequest: TimeInterval
    /// Wall-clock limit of one background transfer.
    public var backgroundTimeoutIntervalForResource: TimeInterval
    /// Wall-clock limit of one foreground transfer.
    public var foregroundTimeoutIntervalForResource: TimeInterval
    public var waitsForConnectivity: Bool
    public var logLevel: LogLevel
    /// Test hook: custom `URLProtocol` classes for the foreground session.
    public var foregroundProtocolClasses: [AnyClass]?
    /// How many background uploads may be in the session at once. `1` (the default) runs one upload at a
    /// time. A value below `1` counts as `1`.
    ///
    /// With a larger value `startBackground` hands up to this many transfers to the background session and
    /// only waits when that many are already live, so the system can run them while the app is suspended.
    /// It is an upper bound: the system decides how many transfers of a background session really run in
    /// parallel. The session's `httpMaximumConnectionsPerHost` is raised to this value when it is lower.
    ///
    /// A foreground upload (`uploadForeground`) still runs alone, whatever this value is.
    public var maximumConcurrentUploads: Int

    public init(
        backgroundSessionIdentifier: String? = nil,
        storageDirectory: URL,
        allowsCellularAccess: Bool = true,
        timeoutIntervalForRequest: TimeInterval = 60 * 60,
        backgroundTimeoutIntervalForResource: TimeInterval = 24 * 60 * 60,
        foregroundTimeoutIntervalForResource: TimeInterval = 60 * 60,
        waitsForConnectivity: Bool = true,
        logLevel: LogLevel = .none,
        foregroundProtocolClasses: [AnyClass]? = nil,
        maximumConcurrentUploads: Int = 1
    ) {
        self.backgroundSessionIdentifier = backgroundSessionIdentifier
        self.storageDirectory = storageDirectory
        self.allowsCellularAccess = allowsCellularAccess
        self.timeoutIntervalForRequest = timeoutIntervalForRequest
        self.backgroundTimeoutIntervalForResource = backgroundTimeoutIntervalForResource
        self.foregroundTimeoutIntervalForResource = foregroundTimeoutIntervalForResource
        self.waitsForConnectivity = waitsForConnectivity
        self.logLevel = logLevel
        self.foregroundProtocolClasses = foregroundProtocolClasses
        self.maximumConcurrentUploads = maximumConcurrentUploads
    }

    /// The number of upload slots: `maximumConcurrentUploads`, at least `1`.
    var uploadSlotCount: Int {
        max(1, maximumConcurrentUploads)
    }
}

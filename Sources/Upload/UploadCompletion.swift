import Foundation

/// Pure evaluation of a finished upload task. Same gates as a normal request, plus a full-send check.
public enum UploadCompletion {
    public enum Outcome: Equatable, Sendable {
        case success(responseBody: Data)
        case failure(UploadFailure)
    }

    /// - A transport error fails first.
    /// - The whole request body must have been sent.
    /// - The status must be 2xx.
    /// - The response body must be non-empty, unless `acceptsEmptyResponseBody` is `true` (an S3 presigned
    ///   `PUT` answers `200 OK` with no body) or the status is `204 No Content` (for example a tus `PATCH`).
    ///   Those succeed with an empty body.
    ///
    /// `acceptsEmptyResponseBody` defaults to `false`. `UploadManager` passes the request's rule
    /// (`UploadRequest.acceptsEmptyResponseBody`).
    public static func evaluate(
        transportError: Bool,
        transportDescription: String = "",
        httpStatusCode: Int?,
        responseBody: Data?,
        bytesSent: Int64,
        bytesExpected: Int64,
        acceptsEmptyResponseBody: Bool = false
    ) -> Outcome {
        if transportError { return .failure(.transport(transportDescription)) }
        if bytesExpected > 0, bytesSent < bytesExpected {
            return .failure(.incompleteSend(sent: bytesSent, expected: bytesExpected))
        }
        guard let httpStatusCode else { return .failure(.missingResponse) }
        guard (200..<300).contains(httpStatusCode) else {
            return .failure(.httpStatus(httpStatusCode))
        }
        if acceptsEmptyResponseBody || httpStatusCode == 204 {
            return .success(responseBody: responseBody ?? Data())
        }
        guard let responseBody, !responseBody.isEmpty else {
            return .failure(.missingResponse)
        }
        return .success(responseBody: responseBody)
    }
}

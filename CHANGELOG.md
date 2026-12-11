# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [3.1.0] - 2026-12-11

### Added
- **Concurrent background uploads:** `UploadManagerConfig.maximumConcurrentUploads` (`Int`,
  default `1`). With a value above `1`, `startBackground` hands up to that many transfers to
  the background session and waits only while that many are live, so the system can run them
  while the app is suspended. The default keeps one upload at a time. The background session's
  `httpMaximumConnectionsPerHost` is raised to the value when it is lower. A foreground upload
  still runs alone.
- **Task priority:** `UploadRequest.priority` (`Float?`) is set as the task's
  `URLSessionTask.priority` when the upload starts, in both sessions. `nil`, the default, keeps
  URLSession's `0.5`. `URLSessionTask.highPriority` is `0.75`, and `1.0` is allowed. A value
  outside `0...1` is clamped. The priority is not stored in `UploadJob`: the manager sets it
  once, when it creates the task.
- **Upload diagnostics:** `UploadManager.liveTaskStates()` returns one `UploadTaskState` for
  each task the background session still has. It holds the job id, the `URLSessionTask.State`,
  `countOfBytesSent`, `countOfBytesExpectedToSend`, `priority` and `isWaitingForConnectivity`.
  URLSession reports a task as waiting for connectivity only in a session that is not a
  background session, so for a real background session that flag stays `false`.
- `UploadManager.removeOrphanBodyFiles(keeping:)` deletes the body files in `storageDirectory`
  that belong to no upload, and returns their job ids.

### Fixed
- **Leftover body files:** a background start writes its body file first, then waits for an
  upload slot, and stores its job only after the wait. When the app was terminated during the
  wait, `<job id>.multipart` stayed in `storageDirectory` for good. For a raw body that file is
  a copy of the whole upload. The manager now deletes the body files that belong to no upload.
  A file is kept when a job is stored for its id, when the session has a task for it, or while
  a start is using it. The manager does this when it creates the background session and in
  `reattachBackgroundSession()`.
- **Cancelling a start that waits:** `cancelJobs(matching:)` and `cancelAll()` did not reach a
  background start that was still waiting for a slot, because it has no job record yet. It
  started later anyway. They now cancel it, and so does `abandon(id:)`: its `startBackground`
  call throws `CancellationError`, its body file is removed and no result is reported.
- **Crash on a missing body file:** a background session raises an Objective-C exception for
  an upload task whose file cannot be read. That happened when the body file of a start was
  deleted while the start waited for its slot, for example by `abandon(id:)`. `startBackground`
  now throws `UploadFailure.invalidRequest` when the file is gone, and `abandon(id:)` leaves
  the file to the start it cancels.
- **Background session created twice:** several first uses of a manager at the same moment,
  for example six `startBackground` calls in parallel, could each create the background
  session. Each session is now created once.
- **Job id with a path separator:** an id such as `../x` put the body file outside
  `storageDirectory`. `startBackground` and `uploadForeground` now throw `.invalidRequest` for
  an id that contains `/`.
- **Two starts with one id:** a start whose id was still in use by a running upload replaced
  that upload's body file. It now waits for that upload before it writes its body.

### Docs
- The README covers concurrent uploads, task priority, `liveTaskStates()` and the body file
  cleanup.

## [3.0.1] - 2026-12-11

### Fixed
- **Raw-body uploads reported as failed:** `UploadManager` treated every 2xx response with an
  empty body, except `204`, as `.missingResponse`. A `PUT` to an S3 presigned URL answers
  `200 OK` with no body, so a finished upload came back as a failure. An upload with a
  `rawBody` now succeeds on any 2xx response, with or without a body. This holds for
  foreground uploads, background uploads, and background results that arrive after a
  relaunch. Multipart uploads are unchanged: they still need a response body, except for `204`.
- **Leftover body file:** `startBackground` left the body file it had written in
  `storageDirectory` when the body could not be built, or when the call was cancelled while
  it waited for the running upload. For a raw body that file is a copy of the whole upload.
  It is now removed.

### Added
- `UploadRequest.acceptsEmptyResponseBody` (`Bool?`). `nil`, the default, means `true` for a
  `rawBody` upload and `false` for a multipart upload. Set it to override the default, for
  example `false` to keep the 3.0.0 rule for a raw body.
- `UploadJob.acceptsEmptyResponseBody` stores the rule with the job. Jobs stored by 3.0.0
  still load and keep the 3.0.0 rule.
- `UploadCompletion.evaluate` has a new `acceptsEmptyResponseBody` parameter. It defaults to
  `false`, so existing calls behave as before.

### Docs
- The README shows a raw-body upload and lists when a result counts as a success.

## [3.0.0] - 2026-11-23

### Fixed
- **Session leak:** `APIClient` created a new `URLSession` for every request and never
  invalidated it, so sessions and their delegates piled up for the life of the client.
  All requests now share one long-lived session, which also brings back connection, TLS
  and HTTP/2 reuse. Uploads with progress and Combine streams get a short-lived session
  that is invalidated as soon as the task finishes.
- **Wrong request retried under concurrency:** retries went through a queue shared by the
  whole client and picked its last entry, so when two requests failed at once, one could
  be retried with the other's `URLRequest`. Each retry now uses only its own request.
- **async/await cancellation:** cancelling the calling `Task` now cancels the underlying
  `URLSessionTask` and any pending retry. Before, requests ran in a detached task and
  kept going after cancellation.
- **Upload retries:** a retried upload was sent as a plain data request with no body, and
  transport errors and non-2xx responses on uploads were never retried. Retries now
  rebuild the multipart body and go through the same policy as other requests.
- Combine uploads and streams now cancel their `URLSessionTask` when the subscriber cancels.
- A Combine stream now cancels its task when a line fails to decode, instead of leaving
  it running after the publisher has failed.
- **iOS and tvOS builds:** 2.2.2 did not compile for iOS or tvOS. The upload body writers
  used `FileHandle` APIs that need 13.4 while the package targets 13.0; they now fall back
  on older systems.
- `APIClient` no longer mutates the `URLSessionConfiguration` you pass in.
- The example app's local package path no longer depends on the name of the checkout folder.

### Changed (breaking)
- `NetworkError` has a new case, `.invalidRequest(Error)`. Endpoints whose
  `asURLRequest()` throws (bad URL, encoding failure) now surface that error instead of
  `.unknown`. Exhaustive `switch` statements over `NetworkError` need a new case.
- `DefaultRetryHandler` now retries only transient failures of idempotent requests:
  - methods `GET`, `HEAD`, `PUT`, `DELETE`, `OPTIONS` and `TRACE`
  - status codes 408, 429, 500, 502, 503 and 504
  - transient `URLError`s

  It uses exponential backoff with jitter (0.5s base, 30s cap). Before, it retried every
  error, including `POST` and 4xx responses, immediately. To restore the old timing pass
  `baseDelay: 0`, and to opt methods back in use `retryableMethods`.
- `RetryHandler` has a new requirement, `retryDelay(for:error:attempt:)`, with a default
  implementation that returns `0`.
- `updateDefaultCacheStrategy(_:)` and `updateCacheConfiguration(_:)` without
  invalidation let in-flight requests finish, and apply to the next request.

### Added
- `NetworkError.isCancellation`.
- Default implementations of `RetryHandler.shouldRetryAsync` and
  `modifyRequestForRetryAsync` that call the synchronous versions, so custom handlers only
  need `numberOfRetries`, `shouldRetry` and `modifyRequestForRetry`.
- `DefaultRetryHandler` options: `retryableMethods`, `retryableStatusCodes`, `baseDelay`,
  `maximumDelay` and `jitter`.
- `APIClient` tests built on a `URLProtocol` stub. They cover session reuse, concurrent
  retries, cancellation, upload retries and error mapping.
- GitHub Actions CI: SwiftPM build and test on macOS, builds for iOS, tvOS and watchOS,
  tests on the iOS Simulator, and an example app build. A manual release workflow tests
  the chosen commit, then creates the tag and the GitHub release from this changelog.

### Docs
- The README install line pointed at `from: "1.0.0"`, which resolves to the old
  1.x `SRNetworkManager` releases. It now says `from: "3.0.0"`.
- Removed the stale branch comparison table and the broken `.github/ABOUT.md` link.
- Documented the retry policy, backoff and session reuse.

## [2.2.2]

Last release before this changelog was started. See the
[GitHub releases](https://github.com/siamakrostami/Simorgh/releases) for earlier history.

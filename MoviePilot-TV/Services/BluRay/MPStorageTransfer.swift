import Foundation

extension DiscError {
  nonisolated static func transientNetwork(_ error: Error) -> Bool {
    if case APIError.networkError(let underlying) = error { return transientNetwork(underlying) }
    guard let url = error as? URLError else { return false }
    return [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet,
      .cannotFindHost, .dnsLookupFailed].contains(url.code)
  }

  nonisolated static let reconnectWindow: Duration = .seconds(35)

  nonisolated static func retryDelay(_ attempt: Int) -> Duration {
    .milliseconds(250 << min(4, max(0, attempt - 1)))
  }

  /// 一次连续断网只使用一个恢复窗口。不能把下载失败的元数据当成盘上没有该文件。
  @MainActor static func readingDisc<T: Sendable>(
    window: Duration = reconnectWindow, _ read: () async throws -> T
  ) async throws -> T {
    var firstFailure: ContinuousClock.Instant?
    var attempt = 0
    while true {
      try Task.checkCancellation()
      do { return try await read() }
      catch {
        try Task.checkCancellation()
        guard canRetryRead(error) else { throw error }
        let now = ContinuousClock.now
        let start = firstFailure ?? now
        firstFailure = start
        attempt += 1
        let delay = retryDelay(attempt)
        guard start.duration(to: now) + delay < window else { throw DiscError.interrupted }
        try await Task.sleep(for: delay)
      }
    }
  }

  nonisolated static func canRetryRead(_ error: Error) -> Bool {
    if let failure = error as? AuthenticationRecoveryFailure { return failure.canRetryRead }
    if transientNetwork(error) || error as? DiscError == .interrupted { return true }
    if case .http(let code) = sanitized(error) { return [502, 503, 504].contains(code) }
    return false
  }
}

/// 每个文件在探测、解封装、字幕和预览之间共享响应身份，不共享游标。
nonisolated final class DiscRevision: @unchecked Sendable {
  private let lock = NSLock()
  private var opened = false
  private var tag: String?
  private var modified: String?

  var ifRange: String? {
    lock.withLock { tag.flatMap { $0.hasPrefix("\"") && $0.hasSuffix("\"") ? $0 : nil } }
  }

  func accept(_ response: HTTPURLResponse) throws {
    let next = response.value(forHTTPHeaderField: "ETag")
    let date = response.value(forHTTPHeaderField: "Last-Modified")
    try lock.withLock {
      if opened && (tag != next || modified != date) { throw DiscError.changed }
      tag = next
      modified = date
      opened = true
    }
  }
}

/// 一次传输。响应头通过校验后才向消费者交付字节。视频只保留尚未交付的窗口。
nonisolated final class MPStorageTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  struct Video: Sendable {
    let start: Int64
    let revision: DiscRevision
    var continuesWindow = false
    let receive: @Sendable (Data, URLSessionDataTask) -> Bool
  }

  let size: Int64
  let video: Video?
  private let range: Range<Int64>?
  private let redirect: RequestRedirectDelegate
  private let lock = NSLock()
  private var task: URLSessionDataTask?
  private var cancelled = false
  private var continuation: CheckedContinuation<Data, Error>?
  // 以下只在 URLSession 自有的串行回调队列上使用。
  private var body = Data()
  private var received: Int64 = 0
  private var expected: Int64?
  private var refusal: DiscError?

  init(size: Int64, video: Video?, range: Range<Int64>? = nil, redirect: RequestRedirectDelegate) {
    self.size = size
    self.video = video
    self.range = range
    self.redirect = redirect
  }

  func run(_ request: URLRequest, on session: URLSession) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          guard !cancelled else {
            continuation.resume(throwing: CancellationError())
            return
          }
          let task = session.dataTask(with: request)
          task.delegate = self
          self.task = task
          self.continuation = continuation
          task.resume()
        }
      }
    } onCancel: {
      self.lock.withLock {
        self.cancelled = true
        self.task?.cancel()
      }
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    redirect.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request,
      completionHandler: completionHandler)
  }

  static func length(of response: HTTPURLResponse, start: Int64?, size: Int64, ifRange: Bool = false) throws -> Int64 {
    let status = response.statusCode
    if (200...299).contains(status), response.mimeType?.lowercased().contains("json") == true {
      throw DiscError.downloadRejected
    }
    if status == 200, ifRange { throw DiscError.changed }
    guard status == (start == nil ? 200 : 206) else {
      if status == 200 || status == 206 { throw DiscError.range }
      throw DiscError.http(status)
    }
    guard size > 0, response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true
    else { throw DiscError.range }
    var length = size
    if let start {
      guard let value = response.value(forHTTPHeaderField: "Content-Range"),
        let match = value.lowercased().wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+)/),
        Int64(match.output.1) == start, let end = Int64(match.output.2), end >= start, end < size,
        Int64(match.output.3) == size else { throw DiscError.range }
      length = end - start + 1
    }
    if let header = response.value(forHTTPHeaderField: "Content-Length"), Int64(header) != length {
      throw DiscError.range
    }
    return length
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    do {
      guard let http = response as? HTTPURLResponse, redirect.failure(for: response) == nil else { throw DiscError.range }
      expected = try Self.length(of: http, start: video?.start ?? range?.lowerBound, size: size,
        ifRange: dataTask.currentRequest?.value(forHTTPHeaderField: "If-Range") != nil)
      if let range, expected != range.upperBound - range.lowerBound { throw DiscError.range }
      try video?.revision.accept(http)
      completionHandler(.allow)
    } catch {
      refusal = error as? DiscError ?? .range
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard refusal == nil, let expected, Int64(data.count) <= expected - received else {
      refusal = .range
      dataTask.cancel()
      return
    }
    received += Int64(data.count)
    if let video {
      if !video.receive(data, dataTask) { dataTask.cancel() }
    } else {
      body.append(data)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let completion = lock.withLock {
      defer { self.continuation = nil; self.task = nil }
      return (continuation, cancelled)
    }
    if completion.1 { completion.0?.resume(throwing: CancellationError()) }
    else if let failure = completionError(error) { completion.0?.resume(throwing: failure) }
    else { completion.0?.resume(returning: body) }
  }

  // 只容忍已完整接收且通过头部校验的响应在连接收尾时掉线。取消、身份与长度错误始终优先。
  func completionError(_ error: Error?) -> Error? {
    if let refusal { return refusal }
    if let error, expected != received || !DiscError.transientNetwork(error) { return error }
    return expected == received ? nil : DiscError.interrupted
  }
}

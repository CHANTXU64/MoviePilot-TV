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
  private struct Validators: Equatable {
    let tag: String?
    let modified: String?

    init(_ response: HTTPURLResponse) {
      tag = response.value(forHTTPHeaderField: "ETag")
      modified = response.value(forHTTPHeaderField: "Last-Modified")
    }
  }

  private let lock = NSLock()
  private var accepted: Validators?

  var strongETag: String? {
    lock.withLock { accepted?.tag.flatMap { $0.hasPrefix("\"") && $0.hasSuffix("\"") ? $0 : nil } }
  }

  /// 被拒收的整文件响应只能提供变化证据。缺失的字段不能证明文件被换过。
  func conflicts(with response: HTTPURLResponse) -> Bool {
    guard let previous = lock.withLock({ accepted }) else { return false }
    let next = Validators(response)
    if let a = previous.tag, let b = next.tag, a != b { return true }
    if let a = previous.modified, let b = next.modified, a != b { return true }
    return false
  }

  func accept(_ response: HTTPURLResponse) throws {
    let next = Validators(response)
    try lock.withLock {
      if let accepted, accepted != next { throw DiscError.changed }
      accepted = next
    }
  }
}

/// 一次传输。响应头通过校验后才向消费者交付字节。视频只保留尚未交付的窗口。
nonisolated final class MPStorageTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  struct Video: Sendable {
    static let maximumLength: Int64 = 4 << 20

    let range: Range<Int64>
    var start: Int64 { range.lowerBound }
    let revision: DiscRevision
    var continuesWindow = false
    let receive: @Sendable (Data) -> Bool

    func validate(size: Int64?) throws {
      guard let size, start >= 0, !range.isEmpty, range.upperBound <= size,
        range.upperBound - start <= Self.maximumLength else { throw DiscError.range }
    }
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
    self.range = video?.range ?? range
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

  static func length(of response: HTTPURLResponse, start: Int64?, size: Int64, revision: DiscRevision? = nil) throws -> Int64 {
    let status = response.statusCode
    if (200...299).contains(status), let type = response.mimeType?.lowercased() {
      if type.contains("json") { throw DiscError.downloadRejected }
      // 代理错误页的长度和版本头不属于视频。合法的 206 分段也可能被推断为 text/plain。
      let isPage = type == "text/html" || type == "application/xhtml+xml"
      if start != nil, revision != nil, isPage || (status == 200 && type.hasPrefix("text/")) {
        throw DiscError.range
      }
    }
    let identity = (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    if status == 200, start != nil, let revision {
      if revision.conflicts(with: response) { throw DiscError.changed }
      if identity, let header = response.value(forHTTPHeaderField: "Content-Length"),
        let length = Int64(header), length >= 0, length != size { throw DiscError.changed }
      throw DiscError.range
    }
    // 文件截短到本次起点之前，MP 会在 416 的 Content-Range 里给出新的总长度。
    if status == 416, revision != nil, let value = response.value(forHTTPHeaderField: "Content-Range"),
      let match = value.lowercased().wholeMatch(of: /bytes \*\/([0-9]+)/),
      let total = Int64(match.output.1), total != size { throw DiscError.changed }
    guard status == (start == nil ? 200 : 206) else {
      if status == 200 || status == 206 { throw DiscError.range }
      throw DiscError.http(status)
    }
    guard size > 0, identity else { throw DiscError.range }
    var length = size
    if let start {
      guard let value = response.value(forHTTPHeaderField: "Content-Range"),
        let match = value.lowercased().wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+)/),
        Int64(match.output.1) == start, let end = Int64(match.output.2), end >= start,
        let total = Int64(match.output.3), end < total else { throw DiscError.range }
      guard total == size else { throw revision == nil ? DiscError.range : DiscError.changed }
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
      expected = try Self.length(of: http, start: range?.lowerBound, size: size, revision: video?.revision)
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
      if !video.receive(data) { dataTask.cancel() }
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

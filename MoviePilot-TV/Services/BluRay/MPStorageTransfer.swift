import Foundation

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
    let receive: @Sendable (Data, URLSessionDataTask) -> Bool
  }

  let size: Int64
  let video: Video?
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

  init(size: Int64, video: Video?, redirect: RequestRedirectDelegate) {
    self.size = size
    self.video = video
    self.redirect = redirect
  }

  func run(_ request: URLRequest) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.withLock {
          self.task = task
          self.continuation = continuation
          if cancelled { task.cancel() } else { task.resume() }
        }
        session.finishTasksAndInvalidate()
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
      expected = try Self.length(of: http, start: video?.start, size: size,
        ifRange: dataTask.currentRequest?.value(forHTTPHeaderField: "If-Range") != nil)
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
    else if let refusal { completion.0?.resume(throwing: refusal) }
    else if let error { completion.0?.resume(throwing: error) }
    else if expected != received { completion.0?.resume(throwing: DiscError.interrupted) }
    else { completion.0?.resume(returning: body) }
  }
}

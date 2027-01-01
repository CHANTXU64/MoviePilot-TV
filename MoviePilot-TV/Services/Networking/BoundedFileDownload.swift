import Foundation

/// 使用会话现有的传输和跳转策略。每个任务独占一个接收器，响应和数据由 URLSession 串行交付。
nonisolated final class BoundedFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  /// 只有校验通过并移入本次播放目录的文件才会保留。取消、换票、会话作废都释放本次临时文件。
  nonisolated final class File: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    deinit { try? FileManager.default.removeItem(at: url) }
  }

  nonisolated enum Body: Sendable {
    case file(File)
    case error(Data)
  }

  private typealias ResultStream = AsyncThrowingStream<(Body, URLResponse), Error>
  private let result: ResultStream.Continuation
  private let redirect: RequestRedirectDelegate
  private let limit: Int
  private var file: File?
  private var handle: FileHandle?
  private var received = 0
  private var errorBody = Data()
  private var response: URLResponse?
  private var isErrorResponse = false
  private var failure: Error?
  private static let errorLimit = 8192

  private init(limit: Int, redirect: RequestRedirectDelegate, result: ResultStream.Continuation) {
    self.limit = limit
    self.redirect = redirect
    self.result = result
  }

  @MainActor static func download(
    for request: URLRequest, in session: URLSession, redirect: RequestRedirectDelegate,
    limit: Int
  ) async throws -> (Body, URLResponse) {
    try Task.checkCancellation()
    let (stream, result) = ResultStream.makeStream()
    let task = session.dataTask(with: request)
    task.delegate = BoundedFileDownload(limit: limit, redirect: redirect, result: result)
    defer { task.cancel() }
    task.resume()
    for try await value in stream { return value }
    throw CancellationError()
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    redirect.urlSession(session, task: task, willPerformHTTPRedirection: response,
      newRequest: request, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    self.response = response
    let status = (response as? HTTPURLResponse)?.statusCode
    isErrorResponse = status != 200
    if isErrorResponse {
      // 认证质询和拒绝的跳转只需响应头。其余错误与事件流一样只取少量正文。
      if status == 401 || redirect.failure(for: response) != nil { completionHandler(.cancel); return }
      DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak dataTask] in dataTask?.cancel() }
    } else {
      guard response.expectedContentLength <= limit else {
        failure = URLError(.dataLengthExceedsMaximum)
        completionHandler(.cancel)
        return
      }
      do {
        let file = File()
        try Data().write(to: file.url, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: file.url)
        self.file = file
      } catch {
        failure = error
        completionHandler(.cancel)
        return
      }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
    guard failure == nil else { return }
    if isErrorResponse {
      errorBody.append(chunk.prefix(Self.errorLimit - errorBody.count))
      if errorBody.count == Self.errorLimit { dataTask.cancel() }
      return
    }
    do {
      guard chunk.count <= limit - received else { throw URLError(.dataLengthExceedsMaximum) }
      guard let handle else { throw URLError(.cannotWriteToFile) }
      try handle.write(contentsOf: chunk)
      received += chunk.count
    } catch {
      failure = error
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    defer { file = nil }
    do {
      try handle?.close()
      if let failure { throw failure }
      if isErrorResponse, let response {
        result.yield((.error(errorBody), response))
      } else {
        if let error { throw error }
        guard let file, let response else { throw URLError(.badServerResponse) }
        guard received > 0 else { throw URLError(.zeroByteResource) }
        result.yield((.file(file), response))
      }
      result.finish()
    } catch {
      result.finish(throwing: error)
    }
  }
}

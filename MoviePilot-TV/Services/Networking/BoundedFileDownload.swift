import Foundation

/// 使用会话现有的传输和跳转策略。每个任务独占一个接收器，响应和数据由 URLSession 串行交付。
nonisolated final class BoundedFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private typealias ResultStream = AsyncThrowingStream<(Data, URLResponse), Error>
  private let result: ResultStream.Continuation
  private let redirect: RequestRedirectDelegate
  private let limit: Int
  private var data = Data()
  private var response: URLResponse?
  private var isErrorResponse = false
  private var exceeded = false
  private static let errorLimit = 8192

  private init(limit: Int, redirect: RequestRedirectDelegate, result: ResultStream.Continuation) {
    self.limit = limit
    self.redirect = redirect
    self.result = result
  }

  @MainActor static func data(
    for request: URLRequest, in session: URLSession, redirect: RequestRedirectDelegate, limit: Int
  ) async throws -> (Data, URLResponse) {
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
      exceeded = response.expectedContentLength > limit
      if exceeded { completionHandler(.cancel); return }
      if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
    if isErrorResponse {
      data.append(chunk.prefix(Self.errorLimit - data.count))
      if data.count == Self.errorLimit { dataTask.cancel() }
    } else if !exceeded, chunk.count <= limit - data.count {
      data.append(chunk)
    } else {
      exceeded = true
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if exceeded {
      result.finish(throwing: URLError(.dataLengthExceedsMaximum))
    } else if let response, isErrorResponse || error == nil {
      result.yield((data, response))
      result.finish()
    } else {
      result.finish(throwing: error ?? URLError(.badServerResponse))
    }
  }
}

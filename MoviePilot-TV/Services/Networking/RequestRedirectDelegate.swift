import Foundation

/// 每个任务最多规范化一次，始终用初始请求重建下一跳。
nonisolated final class RequestRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let template: URLRequest
  private let semantics: RequestSemantics
  private let policy: RequestRedirectPolicy
  private let credentials: @Sendable (URL) -> [String: String]
  private let mayRedirect: @Sendable () -> Bool
  private let onRedirectResponse: (@Sendable (HTTPURLResponse, URL) -> Void)?
  private let redirectLimit = APIRedirectLimit()
  private let lock = NSLock()
  private var rejection: RedirectRefusal?

  var refusal: RedirectRefusal? { lock.withLock { rejection } }

  /// 同一业务操作可能先读后写，只按当前网络请求判断结果是否待确认。
  private func failure(_ reason: RedirectRefusal) -> RedirectFailure {
    RedirectFailure(reason: reason, writeUnconfirmed: semantics.hasSideEffects)
  }

  /// 缺少 Location 时 URLSession 可能直接交付 3xx，跳转回调没有机会记录拒绝原因。
  func failure(for response: URLResponse) -> RedirectFailure? {
    if let refusal { return failure(refusal) }
    guard let http = response as? HTTPURLResponse,
      RequestRedirectPolicy.redirectStatusCodes.contains(http.statusCode)
    else { return nil }
    return failure(.unknown)
  }

  /// 系统在交给 delegate 前结束跳转时，也要按配置问题处理。
  func failure(on error: Error) -> RedirectFailure? {
    if let refusal { return failure(refusal) }
    return (error as? URLError)?.code == .httpTooManyRedirects ? failure(.redirectLoop) : nil
  }

  init(
    template: URLRequest, semantics: RequestSemantics, boundary: RequestRedirectPolicy.Boundary,
    credentials: @escaping @Sendable (URL) -> [String: String],
    mayRedirect: @escaping @Sendable () -> Bool = { true },
    onRedirectResponse: (@Sendable (HTTPURLResponse, URL) -> Void)? = nil
  ) {
    self.template = template
    self.semantics = semantics
    policy = RequestRedirectPolicy(boundary: boundary)
    self.credentials = credentials
    self.mayRedirect = mayRedirect
    self.onRedirectResponse = onRedirectResponse
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    switch redirect(response: response, destination: request.url) {
    case .success(let next):
      completionHandler(next)
    case .failure(let reason):
      lock.withLock { rejection = reason }
      completionHandler(nil)
    }
  }

  private func redirect(response: HTTPURLResponse, destination: URL?) -> Result<URLRequest, RedirectRefusal> {
    guard let original = template.url, let destination else { return .failure(.unknown) }
    if let reason = policy.refusal(
      from: original, to: destination, semantics: semantics, status: response.statusCode,
      isFirstRedirect: redirectLimit.claim())
    {
      return .failure(reason)
    }
    guard mayRedirect() else { return .failure(.unknown) }
    if let source = response.url, policy.allows(source) { onRedirectResponse?(response, source) }
    var request = template
    request.url = destination
    for name in ["Authorization", "Cookie", "X-Emby-Token", "X-Emby-Authorization"] {
      request.setValue(nil, forHTTPHeaderField: name)
    }
    for (name, value) in credentials(destination) { request.setValue(value, forHTTPHeaderField: name) }
    return .success(request)
  }
}

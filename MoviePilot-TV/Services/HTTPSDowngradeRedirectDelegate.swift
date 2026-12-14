import Foundation

/// 直连第三方服务时拒绝 HTTPS→HTTP 的跳转；其余跳转沿用 URLSession 的方法/请求头处理。
///
/// 这些通道把 API key 放在 URL query 或请求正文里，不能依赖 ATS：App 为支持用户自填的
/// HTTP MoviePilot 地址已经全局放开明文，系统不会再替这些固定 HTTPS 通道挡住降级。
nonisolated final class HTTPSDowngradeRedirectDelegate: NSObject, URLSessionTaskDelegate,
  @unchecked Sendable
{
  private let lock = NSLock()
  private var blockedInsecureRedirect = false

  var didBlockInsecureRedirect: Bool {
    lock.lock()
    defer { lock.unlock() }
    return blockedInsecureRedirect
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let destination = request.url, !isHTTPSDowngrade(from: response.url, to: destination) else {
      lock.lock()
      blockedInsecureRedirect = true
      lock.unlock()
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }
}

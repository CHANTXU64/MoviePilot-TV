import Foundation
import Kingfisher

/// 通用的 MoviePilot 图片预热器。
/// 接受 APIService 生成的 MP 图片缓存 URL；相同 URL 合并进行中的请求，并短期跳过已成功的请求。
/// 收到有效图片响应头后立即取消响应体，不保存文件，也不在 Apple TV 上解码图片。
@MainActor
final class MPImageWarmer {
  struct Handle: Hashable, Sendable {
    let requestID: UUID
    let ownerID: UUID
    fileprivate let urlKey: String
  }

  private struct ActiveRequest {
    let requestID: UUID
    let task: URLSessionDataTask
    var owners: Set<UUID>
  }

  private weak var apiService: APIService?
  private let sessionDelegate: MPImageWarmSessionDelegate
  private let session: URLSession
  private let recentWarmTTL: TimeInterval
  private let recentWarmLimit: Int
  private let now: @Sendable () -> Date
  private var isTornDown = false
  private var activeRequests: [String: ActiveRequest] = [:]
  private var recentlyWarmedURLs: [String: Date] = [:]

  var activeRequestCount: Int { activeRequests.count }
  var cachedURLCount: Int { recentlyWarmedURLs.count }

  init(
    apiService: APIService,
    configuration: URLSessionConfiguration = MPImageWarmer.makeConfiguration(),
    recentWarmTTL: TimeInterval = 60 * 60,
    recentWarmLimit: Int = 512,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.apiService = apiService
    let sessionDelegate = MPImageWarmSessionDelegate()
    self.sessionDelegate = sessionDelegate
    session = URLSession(
      configuration: configuration,
      delegate: sessionDelegate,
      delegateQueue: nil
    )
    self.recentWarmTTL = recentWarmTTL
    self.recentWarmLimit = recentWarmLimit
    self.now = now
    sessionDelegate.owner = self
  }

  // 显式非隔离析构。tvOS 18 的隔离析构回部署会在 TaskLocal 里释放未分配指针。
  nonisolated deinit {
    session.invalidateAndCancel()
  }

  @discardableResult
  func warm(_ url: URL) async -> Handle? {
    guard let apiService, apiService.useImageCache,
      let key = Self.warmKey(for: url, baseURL: apiService.baseURL)
    else { return nil }
    return warm(url, key: key, apiService: apiService)
  }

  /// 只对已经确认是缓存端点的请求去重，避免其他路径占用同一张原图的名额。
  func warm(_ urls: [URL]) async -> [Handle] {
    guard let apiService, apiService.useImageCache else { return [] }
    var seen = Set<String>()
    return urls.compactMap { url in
      guard let key = Self.warmKey(for: url, baseURL: apiService.baseURL),
        seen.insert(key).inserted
      else { return nil }
      return warm(url, key: key, apiService: apiService)
    }
  }

  #if TESTING
    @discardableResult
    func warm(
      _ url: URL,
      baseURL: String,
      imageCacheEnabled: Bool
    ) async -> Handle? {
      guard imageCacheEnabled, let key = Self.warmKey(for: url, baseURL: baseURL) else { return nil }
      return warm(url, key: key, apiService: nil)
    }
  #endif

  private func warm(_ url: URL, key urlKey: String, apiService: APIService?) -> Handle? {
    guard !isTornDown, !Task.isCancelled else { return nil }
    // 预热不等待也不启动登录恢复。下一次页面下载仍由所属实例按需取凭据。
    if let apiService, !apiService.isValid || apiService.session.ownership.credentialRejected == true { return nil }
    if isRecentlyWarmed(urlKey) {
      Logger.debug("[MPImageWarmer] 已缓存，跳过：\(url.path)")
      return nil
    }

    let ownerID = UUID()
    if var activeRequest = activeRequests[urlKey] {
      activeRequest.owners.insert(ownerID)
      activeRequests[urlKey] = activeRequest
      return Handle(
        requestID: activeRequest.requestID,
        ownerID: ownerID,
        urlKey: urlKey
      )
    }

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    if let requestModifier = apiService?.imageRequestModifier(for: url) {
      guard let modifiedRequest = requestModifier.modified(for: request) else {
        return nil
      }
      request = modifiedRequest
    }

    let requestID = UUID()
    let task = session.dataTask(with: request)
    sessionDelegate.register(apiService?.protectedImageRedirectTracker(for: url), key: urlKey, for: task)
    activeRequests[urlKey] = ActiveRequest(
      requestID: requestID,
      task: task,
      owners: [ownerID]
    )
    task.priority = URLSessionTask.lowPriority
    task.resume()
    return Handle(requestID: requestID, ownerID: ownerID, urlKey: urlKey)
  }

  func cancel(_ handle: Handle) {
    guard var activeRequest = activeRequests[handle.urlKey],
      activeRequest.requestID == handle.requestID
    else {
      return
    }

    activeRequest.owners.remove(handle.ownerID)
    guard activeRequest.owners.isEmpty else {
      activeRequests[handle.urlKey] = activeRequest
      return
    }

    activeRequests.removeValue(forKey: handle.urlKey)
    activeRequest.task.cancel()
    Logger.debug("[MPImageWarmer] 已取消：\(activeRequest.task.originalRequest?.url?.path ?? "")")
  }

  func clear() {
    let requests = activeRequests.values
    activeRequests.removeAll()
    recentlyWarmedURLs.removeAll()
    for request in requests {
      request.task.cancel()
    }
  }

  /// 会话结束时的终态：清空记录后让 URLSession 失效，断开它对 delegate 的强引用。
  /// 与 `clear()` 区分——后者可重复使用，只取消在途预热。
  func tearDown() {
    guard !isTornDown else { return }
    isTornDown = true
    clear()
    session.invalidateAndCancel()
  }

  fileprivate func didReceive(_ response: URLResponse, for task: URLSessionDataTask, key urlKey: String) {
    guard let url = task.originalRequest?.url else { return }
    guard activeRequests[urlKey]?.task.taskIdentifier == task.taskIdentifier else { return }
    activeRequests.removeValue(forKey: urlKey)

    guard let response = response as? HTTPURLResponse,
      (200..<300).contains(response.statusCode),
      response.mimeType?.lowercased().hasPrefix("image/") == true
    else {
      Logger.error("[MPImageWarmer] 响应无效：\(url.path)")
      return
    }

    cacheRecentlyWarmed(urlKey)
    Logger.debug("[MPImageWarmer] 完成：\(url.path)，HTTP \(response.statusCode)")
  }

  fileprivate func didComplete(_ task: URLSessionTask, key urlKey: String, error: Error?) {
    guard let url = task.originalRequest?.url else { return }
    guard activeRequests[urlKey]?.task.taskIdentifier == task.taskIdentifier else { return }
    activeRequests.removeValue(forKey: urlKey)

    Logger.error("[MPImageWarmer] 失败：\(url.path)，\(error?.localizedDescription ?? "未知错误")")
  }

  private func isRecentlyWarmed(_ urlKey: String) -> Bool {
    guard let warmedAt = recentlyWarmedURLs[urlKey] else { return false }
    guard now().timeIntervalSince(warmedAt) < recentWarmTTL else {
      recentlyWarmedURLs.removeValue(forKey: urlKey)
      return false
    }
    return true
  }

  private func cacheRecentlyWarmed(_ urlKey: String) {
    if recentlyWarmedURLs.count >= recentWarmLimit,
      recentlyWarmedURLs[urlKey] == nil,
      let oldestKey = recentlyWarmedURLs.min(by: { $0.value < $1.value })?.key
    {
      recentlyWarmedURLs.removeValue(forKey: oldestKey)
    }
    recentlyWarmedURLs[urlKey] = now()
  }

  nonisolated static func makeConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    // 跳转时的 Cookie 由 tracker 按边界决定；系统 Cookie 桶不能绕过它自动补上。
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    return configuration
  }

  nonisolated static func isWarmable(
    _ url: URL,
    baseURL: String,
    imageCacheEnabled: Bool
  ) -> Bool {
    imageCacheEnabled && warmKey(for: url, baseURL: baseURL) != nil
  }

  /// 预热资格与去重键使用同一个端点判断。只有 MoviePilot 磁盘缓存路由提供原图键。
  nonisolated static func warmKey(for url: URL, baseURL: String) -> String? {
    guard let endpoint = moviePilotImageEndpointSegments(url, baseURL: baseURL),
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    switch endpoint {
    case ["system", "cache", "image"]:
      return items.first { $0.name == "url" && $0.value?.isEmpty == false }?.value
    case ["system", "img", "0"], ["system", "img", "1"]:
      guard items.contains(where: { $0.name == "cache" && $0.value?.lowercased() == "true" }) else { return nil }
      guard let source = items.first(where: { $0.name == "imgurl" && $0.value?.isEmpty == false })?.value else { return nil }
      // 媒体服务器的同一张图可请求多个尺寸，代理参数和嵌套签名都参与去重。
      return endpoint.last == "0" ? url.absoluteString : source
    default:
      return nil
    }
  }
}

final class MPImageWarmSessionDelegate: NSObject, URLSessionDataDelegate,
  @unchecked Sendable
{
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  weak var owner: MPImageWarmer?

  private let lock = NSLock()
  private var requests: [Int: (key: String, tracker: ImageRedirectDelegate?)] = [:]

  func register(_ tracker: ImageRedirectDelegate?, key: String, for task: URLSessionTask) {
    lock.withLock { requests[task.taskIdentifier] = (key, tracker) }
  }

  /// 预热和页面图片使用相同的跳转与凭据规则。
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let tracker = lock.withLock({ requests[task.taskIdentifier]?.tracker }) else {
      completionHandler(ImageRedirectDelegate.publicRequest(request))
      return
    }
    completionHandler(tracker.adjustedRequest(request, response: response))
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let key = lock.withLock { requests[dataTask.taskIdentifier]?.key }
    completionHandler(.cancel)
    guard let key else { return }
    Task { @MainActor [weak owner] in
      owner?.didReceive(response, for: dataTask, key: key)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    let request = lock.withLock { requests.removeValue(forKey: task.taskIdentifier) }
    guard let request, (error as? URLError)?.code != .cancelled else { return }
    Task { @MainActor [weak owner] in
      owner?.didComplete(task, key: request.key, error: error)
    }
  }
}

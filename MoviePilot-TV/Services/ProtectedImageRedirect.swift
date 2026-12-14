import Foundation
import Kingfisher

/// 一次图片下载（可能多跳）在跳转时的状态。
///
/// 受保护图片带着资源 Cookie，默认的跳转处理会把整份请求（含 Cookie）原样交给下一跳；
/// 放开 ATS 之后，https→http 的降级也不会再被系统挡住。规则和 Top Shelf 图片通道一致：
/// 降级一律拒绝；Cookie 只补回受保护的图片边界之内，**离开一次之后就不再回挂**
/// （中间跳转过第三方主机，链条后半段不可信）。
nonisolated final class ProtectedImageRedirectTracker: @unchecked Sendable {
  private let baseURL: String
  private let cookieHeader: @Sendable (URL) -> String?
  private let lock = NSLock()
  private var hasLeftProtectedBoundary = false

  init(baseURL: String, cookieHeader: @escaping @Sendable (URL) -> String?) {
    self.baseURL = baseURL
    self.cookieHeader = cookieHeader
  }

  /// 算出这一跳的请求；返回 nil 表示不跟随。
  func adjustedRequest(_ newRequest: URLRequest, response: HTTPURLResponse) -> URLRequest? {
    guard let destination = newRequest.url else { return nil }
    if response.url?.scheme?.lowercased() == "https",
      destination.scheme?.lowercased() == "http"
    {
      return nil
    }
    let staysProtected = isProtectedMoviePilotImageURL(destination, baseURL: baseURL)
    lock.lock()
    if !staysProtected { hasLeftProtectedBoundary = true }
    let mayAttachCookie = staysProtected && !hasLeftProtectedBoundary
    lock.unlock()

    var redirected = newRequest
    if mayAttachCookie, let cookie = cookieHeader(destination) {
      redirected.setValue(cookie, forHTTPHeaderField: "Cookie")
    } else {
      redirected.setValue(nil, forHTTPHeaderField: "Cookie")
    }
    return redirected
  }
}

/// 受保护图片跳转状态的协调器。
///
/// Kingfisher 会把同一 URL 的并发加载合并成一个底层下载任务，每次跳转再从某个回调的 options 里取跳转处理。
/// 如果每个调用各建一个 tracker，离开受保护边界的历史会随被选中的回调丢失。这里把 tracker 按底层下载任务保存，
/// 同一任务的所有回调共用一份历史；任务释放后由下一次查找或取 handler 时清掉。
nonisolated final class ProtectedImageRedirectCoordinator: @unchecked Sendable {
  private final class Entry {
    weak var downloadTask: AnyObject?
    let tracker: ProtectedImageRedirectTracker

    init(downloadTask: AnyObject, tracker: ProtectedImageRedirectTracker) {
      self.downloadTask = downloadTask
      self.tracker = tracker
    }
  }

  private let baseURL: String
  private let cookieHeader: @Sendable (URL) -> String?
  private let lock = NSLock()
  private var entries: [ObjectIdentifier: Entry] = [:]

  init(baseURL: String, cookieHeader: @escaping @Sendable (URL) -> String?) {
    self.baseURL = baseURL
    self.cookieHeader = cookieHeader
  }

  /// 每次加载取一个 handler；所有 handler 共用按底层下载任务区分的历史。
  func handler() -> ProtectedImageRedirectHandler {
    pruneReleasedTasks()
    return ProtectedImageRedirectHandler(coordinator: self)
  }

  func adjustedRequest(
    _ newRequest: URLRequest, response: HTTPURLResponse, downloadTask: AnyObject
  ) -> URLRequest? {
    let key = ObjectIdentifier(downloadTask)
    lock.lock()
    pruneReleasedTasksLocked()
    let tracker: ProtectedImageRedirectTracker
    if let entry = entries[key], entry.downloadTask === downloadTask {
      tracker = entry.tracker
    } else {
      tracker = ProtectedImageRedirectTracker(baseURL: baseURL, cookieHeader: cookieHeader)
      entries[key] = Entry(downloadTask: downloadTask, tracker: tracker)
    }
    lock.unlock()
    return tracker.adjustedRequest(newRequest, response: response)
  }

  private func pruneReleasedTasks() {
    lock.lock()
    pruneReleasedTasksLocked()
    lock.unlock()
  }

  private func pruneReleasedTasksLocked() {
    entries = entries.filter { $0.value.downloadTask != nil }
  }
}

/// 挂给 Kingfisher 的受保护图片跳转处理：状态按底层下载任务共享。
nonisolated struct ProtectedImageRedirectHandler: ImageDownloadRedirectHandler {
  let coordinator: ProtectedImageRedirectCoordinator

  func handleHTTPRedirection(
    for task: SessionDataTask,
    response: HTTPURLResponse,
    newRequest: URLRequest
  ) async -> URLRequest? {
    coordinator.adjustedRequest(newRequest, response: response, downloadTask: task)
  }
}

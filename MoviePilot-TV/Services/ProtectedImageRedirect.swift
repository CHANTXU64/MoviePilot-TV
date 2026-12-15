import Foundation
import Kingfisher

/// 公开图片无须保存跳转历史，任何一跳都不附加 MoviePilot 凭据。
nonisolated struct PublicImageRedirectHandler: ImageDownloadRedirectHandler {
  func handleHTTPRedirection(
    for task: SessionDataTask, response: HTTPURLResponse, newRequest: URLRequest
  ) async -> URLRequest? {
    ImageRedirectDelegate.publicRequest(newRequest)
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
    let tracker: ImageRedirectDelegate

    init(downloadTask: AnyObject, tracker: ImageRedirectDelegate) {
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

  func adjustedRequest(_ newRequest: URLRequest, downloadTask: AnyObject) -> URLRequest? {
    let key = ObjectIdentifier(downloadTask)
    lock.lock()
    pruneReleasedTasksLocked()
    let tracker: ImageRedirectDelegate
    if let entry = entries[key], entry.downloadTask === downloadTask {
      tracker = entry.tracker
    } else {
      tracker = ImageRedirectDelegate(startedProtected: true, baseURL: baseURL, cookieHeader: cookieHeader)
      entries[key] = Entry(downloadTask: downloadTask, tracker: tracker)
    }
    lock.unlock()
    return tracker.adjustedRequest(newRequest)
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
    coordinator.adjustedRequest(newRequest, downloadTask: task)
  }
}

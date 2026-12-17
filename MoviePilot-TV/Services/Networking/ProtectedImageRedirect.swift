import Foundation
import Kingfisher

/// 受保护图片跳转状态的协调器。
///
/// Kingfisher 会把同一 URL 的并发加载合并成一个底层下载任务，每次跳转再从某个回调的 options 里取跳转处理。
/// 如果每个调用各建一个 tracker，离开受保护边界的历史会随被选中的回调丢失。这里把 tracker 按底层下载任务保存，
/// 同一任务的所有回调共用一份历史；任务释放后由下一次查找或取 handler 时清掉。
nonisolated final class ProtectedImageRedirectCoordinator: @unchecked Sendable {
  final class Entry {
    weak var downloadTask: AnyObject?
    let tracker: ImageRedirectDelegate

    let credential: (ResourceCookieVault, ResourceCookieVault.Request)?

    init(downloadTask: AnyObject, tracker: ImageRedirectDelegate,
      credential: (ResourceCookieVault, ResourceCookieVault.Request)? = nil) {
      self.downloadTask = downloadTask
      self.tracker = tracker
      self.credential = credential
    }
  }

  private let baseURL: String
  private let cookieHeader: @Sendable (URL) -> String?
  private let lock = NSLock()
  private var entries: [ObjectIdentifier: Entry] = [:]

  #if TESTING
    private var bindings = 0
    var bindingsForTesting: Int { lock.withLock { bindings } }
  #endif

  init(baseURL: String, cookieHeader: @escaping @Sendable (URL) -> String?) {
    self.baseURL = baseURL
    self.cookieHeader = cookieHeader
  }

  /// 每次加载取一个 handler；所有 handler 共用按底层下载任务区分的历史。
  func handler(background: Bool = false) -> ProtectedImageRedirectHandler {
    pruneReleasedTasks()
    return ProtectedImageRedirectHandler(coordinator: self, background: background)
  }

  /// 同一 URL 的后来者可能替换跳转回调。第一次启动时就把凭据绑定到底层任务。
  func bind(
    _ task: AnyObject, vault: ResourceCookieVault, resource: ResourceCookieVault.Request
  ) -> Entry {
    lock.withLock {
      #if TESTING
        bindings += 1
      #endif
      let key = ObjectIdentifier(task)
      if let entry = entries[key], entry.downloadTask === task { return entry }
      let tracker = ImageRedirectDelegate(
        startedProtected: true, baseURL: baseURL, cookieHeader: { vault.cookieHeader(for: $0) })
      let entry = Entry(downloadTask: task, tracker: tracker, credential: (vault, resource))
      entries[key] = entry
      return entry
    }
  }

  func adjustedRequest(
    _ newRequest: URLRequest, response: HTTPURLResponse, downloadTask: AnyObject
  ) -> URLRequest? {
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

nonisolated struct ProtectedImageRequestModifier: ImageDownloadRequestModifier {
  let vault: ResourceCookieVault

  func modified(for request: URLRequest) -> URLRequest? {
    var request = request
    if let url = request.url {
      request.setValue(vault.cookieHeader(for: url), forHTTPHeaderField: "Cookie")
    }
    return request
  }
}

/// 每个订阅者绑定到底层任务实际使用的凭据和跳转链，即使它加入时已经换票。
private nonisolated final class BoundImageRequest: ImageDownloadRequestModifier, @unchecked Sendable {
  let vault: ResourceCookieVault
  let resource: ResourceCookieVault.Request
  let coordinator: ProtectedImageRedirectCoordinator
  private let lock = NSLock()
  private var entry: ProtectedImageRedirectCoordinator.Entry?

  init(url: URL, vault: ResourceCookieVault, coordinator: ProtectedImageRedirectCoordinator) {
    self.vault = vault
    self.resource = vault.request(for: url)
    self.coordinator = coordinator
  }

  func modified(for request: URLRequest) -> URLRequest? {
    assert(Thread.isMainThread, "受保护图片必须在主线程启动下载并绑定凭据")
    guard !vault.isRevoked else { return nil }
    var request = request
    request.setValue(resource.header, forHTTPHeaderField: "Cookie")
    return request
  }

  var onDownloadTaskStarted: (@Sendable (DownloadTask?) -> Void)? {
    { [self] download in
      guard let task = download?.sessionTask else { return }
      let bound = coordinator.bind(task, vault: vault, resource: resource)
      lock.withLock { entry = bound }
    }
  }

  func rejection(_ error: Error) -> MPRequestRejection? {
    guard case KingfisherError.responseError(.invalidHTTPStatusCode(let response)) = error,
      [401, 403].contains(response.statusCode), let bound = lock.withLock({ entry }),
      bound.tracker.isProtectedResponse(response), let (vault, resource) = bound.credential else { return nil }
    return MPRequestRejection(status: response.statusCode, failure: error, vault: vault, resource: resource)
  }
}

/// 把下载、等待恢复和重发绑在同一份可取消的 DownloadTask 上。Kingfisher 仍负责合并、解码和缓存。
nonisolated final class ProtectedImageDownloader: ImageDownloader, @unchecked Sendable {
  @MainActor weak var service: APIService?

  override func downloadImage(
    with url: URL, options: KingfisherParsedOptionsInfo,
    completionHandler: (@Sendable (Result<ImageLoadingResult, KingfisherError>) -> Void)? = nil
  ) -> DownloadTask {
    // 内层单次下载也经过这个入口，已绑定单次请求的 modifier 直接交给 Kingfisher。
    if options.requestModifier is BoundImageRequest {
      return super.downloadImage(with: url, options: options, completionHandler: completionHandler)
    }
    let work = Task { @MainActor in
      let result: Result<ImageLoadingResult, KingfisherError>
      do {
        guard let service = self.service, service.isProtectedImageURL(url) else { throw CancellationError() }
        let background = (options.redirectHandler as? ProtectedImageRedirectHandler)?.background
          ?? SessionOperation.isBackground
        let loaded = try await SessionOperation.$isBackground.withValue(background) {
          try await service.performMPRequest(authentication: .resourceCookie) {
            let bound = BoundImageRequest(
              url: url, vault: service.requestCookieVault, coordinator: service.imageRedirectCoordinator)
            var attempt = options
            attempt.requestModifier = bound
            // 外层按调用方的队列回调。内层固定回主线程，结果总在绑定凭据之后处理。
            attempt.callbackQueue = .mainAsync
            do {
              return try await self.download(url, options: attempt)
            } catch {
              if let rejection = bound.rejection(error) { throw rejection }
              throw error
            }
          }
        }
        try Task.checkCancellation()
        guard service.isValid else { throw CancellationError() }
        result = .success(loaded)
      } catch let error as KingfisherError {
        result = .failure(error)
      } catch is CancellationError {
        result = .failure(.requestError(reason: .asyncTaskContextCancelled))
      } catch {
        result = .failure(.responseError(reason: .URLSessionError(error: error)))
      }
      options.callbackQueue.execute { completionHandler?(result) }
    }
    // 页面通过返回的句柄取消整个任务。Kingfisher 的 cancelAll() 只取消底层下载，
    // 会话拆除时 APIService.invalidate() 还会终止认证等待并阻止旧实例重发。
    return DownloadTask(cancelling: work)
  }

  /// Kingfisher 按 Swift 5 编译，它的 async downloadImage 会离开主线程。这里在主线程同步启动：
  /// 取 Cookie、开始或加入底层下载、绑定凭据都在收到响应前完成，凭据也不会在切换线程的间隙被撤销。
  @MainActor
  private func download(_ url: URL, options: KingfisherParsedOptionsInfo) async throws -> ImageLoadingResult {
    let cancellation = PendingDownloadCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        cancellation.set(downloadImage(with: url, options: options) { continuation.resume(with: $0) })
      }
    } onCancel: {
      cancellation.cancel()
    }
  }
}

/// 取消可能早于下载句柄返回，先记下，拿到句柄时立即取消。
private nonisolated final class PendingDownloadCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var task: DownloadTask?
  private var cancelled = false

  func set(_ task: DownloadTask) {
    let cancelNow = lock.withLock {
      self.task = task
      return cancelled
    }
    if cancelNow { task.cancel() }
  }

  func cancel() {
    let task = lock.withLock {
      cancelled = true
      return self.task
    }
    task?.cancel()
  }
}

/// 挂给 Kingfisher 的受保护图片跳转处理：状态按底层下载任务共享。
nonisolated struct ProtectedImageRedirectHandler: ImageDownloadRedirectHandler {
  let coordinator: ProtectedImageRedirectCoordinator
  let background: Bool

  func handleHTTPRedirection(
    for task: SessionDataTask,
    response: HTTPURLResponse,
    newRequest: URLRequest
  ) async -> URLRequest? {
    coordinator.adjustedRequest(newRequest, response: response, downloadTask: task)
  }
}

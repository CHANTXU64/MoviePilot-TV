import Combine
import Foundation

/// 搜索页聚合标签在搜索框为空时显示的「热门」海报行。
///
/// 数据与主屏货架取同一档：`TopShelfManager.selection`；用户关掉主屏货架时退回默认档。
/// 一页内取一次后复用，不因为清空搜索框反复请求；账号或货架那一档变化时整个作废重取。
@MainActor
final class SearchTrendingModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 一次取数所需的目标：换账号、换货架都必须重新取。
  struct Request: Equatable {
    let shelfID: String
    let title: String
    let requestPath: String
    let isSubscriptionShare: Bool
    let profileKey: String
    /// 这一档对应的主屏货架；有了它才能按 `AccessPolicy.canPublish` 判权限。
    var selection: TopShelfSelection? = nil
  }

  @Published private(set) var items: [MediaInfo] = []
  @Published private(set) var isLoading = false
  @Published private(set) var errorMessage: String?

  private let apiService: APIService
  private let fetchRecommend: @MainActor (String) async throws -> [MediaInfo]
  private let fetchSubscriptionShares: @MainActor (String) async throws -> [SubscribeShare]
  private let runs: SearchRunGate
  @Published private var loadedRequest: Request?
  @Published private(set) var interruptedRequest: Request?
  private var displayedRequest: Request?
  private var accessObservation: AnyCancellable?

  init(
    apiService: APIService,
    fetchRecommend: (@MainActor (String) async throws -> [MediaInfo])? = nil,
    fetchSubscriptionShares: (@MainActor (String) async throws -> [SubscribeShare])? = nil
  ) {
    self.apiService = apiService
    self.fetchRecommend =
      fetchRecommend ?? { [apiService] path in
        try await apiService.fetchRecommend(path: path, page: 1)
      }
    self.fetchSubscriptionShares =
      fetchSubscriptionShares ?? { [apiService] path in
        try await apiService.fetchSubscriptionShares(path: path, page: 1)
      }
    self.runs = SearchRunGate(apiService: apiService, permission: .discovery)
    accessObservation = apiService.popularSubscriptionAccessChanges.sink { [weak self] _ in
      guard let self, let request = self.displayedRequest, !self.canPublish(request) else { return }
      self.clearRequest()
    }
  }

  /// 首次加载和手动重试都由搜索页同一个可取消的可见性任务执行。
  func requestToLoad(_ request: Request?) -> Request? {
    request == loadedRequest || request == interruptedRequest ? nil : request
  }

  func requestRetry(_ request: Request) {
    guard !isLoading else { return }
    if interruptedRequest == request {
      interruptedRequest = nil
    } else if loadedRequest == request, errorMessage != nil {
      loadedRequest = nil
    }
  }

  func load(_ request: Request) async {
    guard !Task.isCancelled, loadedRequest != request else { return }
    await reload(request)
  }

  /// 这一档能不能取：以 `AccessPolicy.canPublish` 为准（分享档看订阅分享、探索档看探索、
  /// 普通推荐档看推荐）。没有货架信息的旧调用方退回按分享/媒体搜索判定。
  private func canPublish(_ request: Request) -> Bool {
    guard let selection = request.selection else {
      // 旧调用方没有货架信息：入口权限要和发布门禁一致，发布门禁还要求能搜媒体。
      guard apiService.accessPolicy.canSearchMedia,
        apiService.accessPolicy.canReadRecommendation(path: request.requestPath) else { return false }
      return !request.isSubscriptionShare || apiService.accessPolicy.canViewShares
    }
    return apiService.accessPolicy.canPublish(selection)
  }

  private func clearRequest() {
    runs.end()
    items = []
    errorMessage = nil
    isLoading = false
    loadedRequest = nil
    interruptedRequest = nil
    displayedRequest = nil
  }

  func reload(_ request: Request) async {
    guard canPublish(request) else { return clearRequest() }
    interruptedRequest = nil

    // 同一档重试保留已有卡片，切换货架时撤下不匹配的内容。
    if displayedRequest != request {
      items = []
      displayedRequest = request
    }
    loadedRequest = nil
    let run = runs.begin()
    isLoading = true
    errorMessage = nil
    defer {
      if runs.owns(run) {
        isLoading = false
        runs.end(run)
      }
    }

    do {
      let fetched: [MediaInfo]
      let shares: [SubscribeShare]
      if request.isSubscriptionShare {
        shares = try await fetchSubscriptionShares(request.requestPath)
        fetched = shares.map { $0.toMediaInfo(includeShareMetadata: false) }
      } else {
        shares = []
        fetched = try await fetchRecommend(request.requestPath)
      }
      // 切账号或撤权后，旧请求不得把结果写进新会话的页面。
      guard runs.isCurrent(run), canPublish(request),
        request.profileKey == apiService.profileKey
      else { return }
      // 分享转成普通媒体后，同一影片的多个分享会共用卡片身份。
      var seen = Set<String>()
      items = MediaInfo.deduplicate(fetched, existingKeys: &seen)
      loadedRequest = request
      // 热门行和推荐页一样是浏览到的卡片，名字收进补全库。
      if request.isSubscriptionShare {
        // 卡片允许回退到自定义分享标题；补全只取分享指向的片名。
        apiService.accountData.collectSearchNames(shares.compactMap(\.name))
      } else {
        apiService.accountData.collectSearchMedia(items)
      }
    } catch is CancellationError {
      // 离页和旧实例不发布。当前页面的 API 中断保留手动恢复入口，不自动循环请求。
      guard runs.isCurrent(run), canPublish(request), request.profileKey == apiService.profileKey
      else { return }
      interruptedRequest = request
    } catch {
      guard runs.isCurrent(run), canPublish(request),
        request.profileKey == apiService.profileKey
      else { return }
      Logger.error("[SearchTrending] 热门内容加载失败: \(error)")
      errorMessage = APIError.readFailureText(error, fallback: "热门内容加载失败。")
      loadedRequest = request
    }
  }
}

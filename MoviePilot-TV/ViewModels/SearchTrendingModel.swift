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
  private let fetchSubscriptionShares: @MainActor (String) async throws -> [MediaInfo]
  private let runs: SearchRunGate
  private var loadedRequest: Request?

  init(
    apiService: APIService,
    fetchRecommend: (@MainActor (String) async throws -> [MediaInfo])? = nil,
    fetchSubscriptionShares: (@MainActor (String) async throws -> [MediaInfo])? = nil
  ) {
    self.apiService = apiService
    self.fetchRecommend =
      fetchRecommend ?? { [apiService] path in
        try await apiService.fetchRecommend(path: path, page: 1)
      }
    self.fetchSubscriptionShares =
      fetchSubscriptionShares ?? { [apiService] path in
        try await apiService.fetchSubscriptionShares(path: path, page: 1).map { share in
          share.toMediaInfo(includeShareMetadata: false)
        }
      }
    self.runs = SearchRunGate(apiService: apiService, permission: .discovery)
  }

  /// 同一目标只取一次；失败后由用户按「重试」走 `reload`。
  func load(_ request: Request) async {
    guard loadedRequest != request else { return }
    await fetch(request)
  }

  func reload(_ request: Request) async {
    await fetch(request)
  }

  /// 这一档能不能取：以 `AccessPolicy.canPublish` 为准（分享档看订阅分享、探索档看探索、
  /// 普通推荐档看推荐）。没有货架信息的旧调用方退回按分享/媒体搜索判定。
  private func canPublish(_ request: Request) -> Bool {
    guard let selection = request.selection else {
      // 旧调用方没有货架信息：入口权限要和发布门禁一致，发布门禁还要求能搜媒体。
      guard apiService.accessPolicy.canSearchMedia else { return false }
      return !request.isSubscriptionShare || apiService.accessPolicy.canViewShares
    }
    return apiService.accessPolicy.canPublish(selection)
  }

  private func fetch(_ request: Request) async {
    guard canPublish(request) else {
      // 权限变化可能让此前在途的运行仍被当成 current，这里一并作废。
      // 屏幕已经空掉，已加载身份也要清掉：切回有权限的那一档必须能重新拉，
      // 不能因为 `loadedRequest` 还停在上一档被 `load` 的去重挡住。
      runs.end()
      items = []
      errorMessage = nil
      isLoading = false
      loadedRequest = nil
      return
    }

    // 换货架就是换了一份内容：先把上一档清掉，别让旧海报冒充新档，也别让加载指示看不见。
    // 同一档重试时不清，失败时再按 `loadedRequest` 决定要不要保留。
    if loadedRequest != request {
      items = []
      // 数据没了，已加载身份也一起作废：切回上一档要能重新拉，不能被 `load` 的去重挡住。
      loadedRequest = nil
    }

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
      let fetched = try await (request.isSubscriptionShare
        ? fetchSubscriptionShares(request.requestPath)
        : fetchRecommend(request.requestPath))
      // 切账号或撤权后，旧请求不得把结果写进新会话的页面。
      guard runs.isCurrent(run), canPublish(request),
        request.profileKey == apiService.profileKey
      else { return }
      items = fetched
      loadedRequest = request
      // 热门行和推荐页一样是浏览到的卡片，名字收进补全库。
      SearchSuggestionStore.shared.recordMedia(
        fetched, using: apiService, profileKey: request.profileKey)
    } catch is CancellationError {
      // 认证恢复或候选登录会取消在途请求并抛这个；外层 `Task.isCancelled` 仍为 false，
      // 当失败处理会平白弹一条错误，还会把这一档锁成已加载失败的终态。
      return
    } catch {
      guard runs.isCurrent(run), canPublish(request),
        request.profileKey == apiService.profileKey
      else { return }
      Logger.error("[SearchTrending] 热门内容加载失败: \(error)")
      // 只有同一档重试失败才保留已经显示的那一排；换了货架还留着上一档的卡片，
      // 就变成把别的档的内容当成本档的了。
      if loadedRequest != request { items = [] }
      errorMessage = APIError.readFailureText(error, fallback: "热门内容加载失败。")
      loadedRequest = request
    }
  }
}

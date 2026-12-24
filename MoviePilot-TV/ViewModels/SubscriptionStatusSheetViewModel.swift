import Combine
import Foundation

/// 订阅状态面板右栏：每集的播出日期和下载情况、最近活动。面板打开时才读，读不到都不影响左栏。
/// 历史里的只读活动：接口不再给它的集数。
@MainActor
final class SubscriptionStatusSheetViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum ActivityState: Equatable {
    /// MoviePilot 版本较旧，没有活动记录。
    case unsupported
    case loading
    case loaded
    case failed(String)
  }

  @Published private(set) var activityState: ActivityState
  @Published private(set) var days: [SubscriptionActivityDay] = []
  /// 最近一次搜索，左栏的结论要用。自动检查多的时候它不在第一页里，单独读。
  @Published private(set) var latestSearch: SubscriptionActivityEvent?
  /// 还有更早的活动没读。
  @Published private(set) var hasMore = false
  @Published private(set) var airDates: [Int: String] = [:]
  @Published private(set) var obtainedEpisodes: Set<Int>?
  /// 已读到的活动条数，页脚据此接着读下一页。
  var loadedCount: Int { events.count }

  private let apiService: APIService
  private let subscriber: String?
  private let isHistory: Bool
  private let now: () -> Date
  private var events: [SubscriptionActivityEvent] = []
  private var cursor: String?
  private var isLoadingMore = false

  private static let pageSize = 100

  init(
    apiService: APIService, subscriber: String?, isHistory: Bool = false, now: @escaping () -> Date = Date.init
  ) {
    self.apiService = apiService
    self.subscriber = subscriber
    self.isHistory = isHistory
    self.now = now
    activityState = BackendVersionGate.isAvailableForReading(
      since: APIService.subscriptionActivityMinimumVersion, version: apiService.backendVersion)
      ? .loading : .unsupported
  }

  /// 打开面板和订阅有变化时调用。
  func load(_ subscribe: Subscribe) async {
    guard !isHistory else { return await loadActivity(subscribe) }
    async let episodes: Void = loadEpisodes(subscribe)
    await loadActivity(subscribe)
    await episodes
  }

  private func loadActivity(_ subscribe: Subscribe) async {
    guard activityState != .unsupported, let id = subscribe.id else { return }
    let session = apiService.sessionSnapshot()
    async let search = isHistory ? nil : try? apiService.fetchSubscriptionActivity(id: id, kind: "search", limit: 1)
    do {
      let page = try await apiService.fetchSubscriptionActivity(id: id, isHistory: isHistory, limit: Self.pageSize)
      let recentSearch = await search?.items.first
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      latestSearch = recentSearch ?? page.items.first { $0.kind == "search" }
      merge(page)
      activityState = .loaded
    } catch {
      guard !(error is CancellationError), !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      Logger.warning("读取订阅活动失败: \(error)")
      // 已有内容时保留。
      if days.isEmpty { activityState = .failed(APIError.readFailureText(error, fallback: "最近活动加载失败")) }
    }
  }

  /// 第一页和已读的接得上时只更新重合部分，已经往下翻出来的更早活动留着。
  private func merge(_ page: SubscriptionActivityPage) {
    let refreshed = Set(page.items.map(\.id))
    if events.contains(where: { refreshed.contains($0.id) }) {
      events = page.items + events.filter { !refreshed.contains($0.id) }
    } else {
      events = page.items
      cursor = page.nextCursor
    }
    publishDays()
  }

  private func publishDays() {
    let newDays = SubscriptionActivityDay.days(from: events, subscribedBy: subscriber, now: now())
    if days != newDays { days = newDays }
    if hasMore != (cursor != nil) { hasMore = cursor != nil }
  }

  func loadMore(_ subscribe: Subscribe) async {
    guard let id = subscribe.id, let before = cursor, !isLoadingMore else { return }
    isLoadingMore = true
    defer { isLoadingMore = false }
    let session = apiService.sessionSnapshot()
    do {
      let page = try await apiService.fetchSubscriptionActivity(
        id: id, isHistory: isHistory, before: before, limit: Self.pageSize)
      // 等待期间首页可能已经重读过，游标换了就不接。
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session), cursor == before else { return }
      let known = Set(events.map(\.id))
      events += page.items.filter { !known.contains($0.id) }
      cursor = page.items.isEmpty ? nil : page.nextCursor
      publishDays()
    } catch {
      guard !(error is CancellationError), !Task.isCancelled else { return }
      Logger.warning("读取更早的订阅活动失败: \(error)")
      // 收起页脚；重新打开面板会再读。
      cursor = nil
      publishDays()
    }
  }

  private func loadEpisodes(_ subscribe: Subscribe) async {
    guard subscribe.type == "电视剧", let id = subscribe.id else { return }
    let session = apiService.sessionSnapshot()
    if !SubscriptionEpisodeProgress(subscribe).isExact,
      let obtained = try? await apiService.fetchSubscriptionObtainedEpisodes(id: id),
      !Task.isCancelled, apiService.isSessionUnchanged(from: session), obtainedEpisodes != obtained {
      obtainedEpisodes = obtained
    }
    guard let identity = subscribe.identity, identity.source == MediaSource.tmdb.rawValue,
      let tmdbID = Int(identity.mediaId), let season = subscribe.season,
      let episodes = try? await apiService.fetchTmdbEpisodes(
        tmdbID: tmdbID, season: season, episodeGroup: subscribe.episode_group),
      !Task.isCancelled, apiService.isSessionUnchanged(from: session)
    else { return }
    let dates = Dictionary(
      episodes.compactMap { episode in episode.episodeNumber.flatMap { number in episode.airDate.map { (number, $0) } } },
      uniquingKeysWith: { first, _ in first })
    if airDates != dates { airDates = dates }
  }
}

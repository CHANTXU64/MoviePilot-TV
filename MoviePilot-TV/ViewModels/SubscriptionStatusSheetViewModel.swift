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
  /// 更早的活动从哪里接着读，页脚跟着它往下翻；空表示已经到底。
  @Published private(set) var cursor: String?
  var hasMore: Bool { cursor != nil }
  @Published private(set) var airDates: [Int: String] = [:]
  @Published private(set) var obtainedEpisodes: Set<Int>?

  private struct EpisodeFilesTarget: Equatable {
    let id: Int
    let identity: MediaIdentity?
    let season: Int?
    let episodeGroup: String?
  }

  private struct AirDatesTarget: Equatable {
    let tmdbID: Int
    let season: Int
    let episodeGroup: String?
  }

  private let apiService: APIService
  private let subscriber: String?
  private let isHistory: Bool
  private let now: () -> Date
  private var events: [SubscriptionActivityEvent] = []
  private var episodeFilesTarget: EpisodeFilesTarget?
  private var airDatesTarget: AirDatesTarget?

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
    if case .failed = activityState { activityState = .loading }
    let session = apiService.sessionSnapshot()
    async let searchResult: Result<SubscriptionActivityEvent?, Error>? = isHistory ? nil : {
      do {
        return .success(try await apiService.fetchSubscriptionActivity(id: id, kind: "search", limit: 1).items.first)
      } catch {
        return .failure(error)
      }
    }()
    do {
      let page = try await apiService.fetchSubscriptionActivity(id: id, isHistory: isHistory, limit: Self.pageSize)
      let recentSearch = await searchResult
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      let pageSearch = page.items.first { $0.kind == "search" }
      switch recentSearch {
      case .success(let event):
        latestSearch = event ?? pageSearch
      case .failure:
        // 单独查最近搜索临时失败时保留上次读到的，避免左栏原因突然消失。
        if let pageSearch { latestSearch = pageSearch }
      case nil:
        latestSearch = pageSearch
      }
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
  }

  /// 由页脚的 `.task(id: cursor)` 调用，同时最多一个没取消的。不能另加「正在读」的开关：
  /// 换任务时旧的还没退出，新的会被挡掉，页脚就一直转圈。
  func loadMore(_ subscribe: Subscribe) async {
    guard let id = subscribe.id, let before = cursor else { return }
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
      guard !(error is CancellationError), !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      Logger.warning("读取更早的订阅活动失败: \(error)")
      // 收起页脚；重新打开面板会再读。
      cursor = nil
    }
  }

  private func loadEpisodes(_ subscribe: Subscribe) async {
    guard subscribe.type == "电视剧", let id = subscribe.id else {
      episodeFilesTarget = nil
      airDatesTarget = nil
      if obtainedEpisodes != nil { obtainedEpisodes = nil }
      if !airDates.isEmpty { airDates = [:] }
      return
    }
    let session = apiService.sessionSnapshot()
    let filesTarget = EpisodeFilesTarget(
      id: id, identity: subscribe.identity, season: subscribe.season, episodeGroup: subscribe.episode_group)
    if SubscriptionEpisodeProgress(subscribe).isExact {
      episodeFilesTarget = nil
      if obtainedEpisodes != nil { obtainedEpisodes = nil }
    } else {
      if episodeFilesTarget != filesTarget {
        episodeFilesTarget = filesTarget
        if obtainedEpisodes != nil { obtainedEpisodes = nil }
      }
      if let obtained = try? await apiService.fetchSubscriptionObtainedEpisodes(id: id),
        !Task.isCancelled, apiService.isSessionUnchanged(from: session),
        episodeFilesTarget == filesTarget, obtainedEpisodes != obtained {
        obtainedEpisodes = obtained
      }
    }

    let target: AirDatesTarget? = if let identity = subscribe.identity,
      identity.source == MediaSource.tmdb.rawValue,
      let tmdbID = Int(identity.mediaId),
      let season = subscribe.season {
      AirDatesTarget(tmdbID: tmdbID, season: season, episodeGroup: subscribe.episode_group)
    } else {
      nil
    }
    if airDatesTarget != target {
      airDatesTarget = target
      if !airDates.isEmpty { airDates = [:] }
    }
    guard let target,
      let episodes = try? await apiService.fetchTmdbEpisodes(
        tmdbID: target.tmdbID, season: target.season, episodeGroup: target.episodeGroup),
      !Task.isCancelled, apiService.isSessionUnchanged(from: session), airDatesTarget == target
    else { return }
    let dates = Dictionary(
      episodes.compactMap { episode in episode.episodeNumber.flatMap { number in episode.airDate.map { (number, $0) } } },
      uniquingKeysWith: { first, _ in first })
    if airDates != dates { airDates = dates }
  }
}

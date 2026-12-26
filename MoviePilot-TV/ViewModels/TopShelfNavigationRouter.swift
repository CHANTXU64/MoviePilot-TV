import Combine
import Foundation

nonisolated struct PendingTopShelfRoute: Identifiable, Equatable {
  private(set) var id: UUID
  let payload: TopShelfRoutePayload
  let media: MediaInfo
  /// 卡片在主屏上的那张图，详情页打开时先垫着。
  let localPosterURL: URL?
  /// 打开在哪个 Tab。
  private(set) var targetTab: ContentViewModel.Tab

  init?(id: UUID = UUID(), payload: TopShelfRoutePayload, localPosterURL: URL? = nil) {
    guard let media = TopShelfNavigationRouter.media(from: payload) else { return nil }
    self.id = id
    self.payload = payload
    self.media = media
    self.localPosterURL = localPosterURL
    targetTab = Self.tab(for: payload)
  }

  private static func tab(for payload: TopShelfRoutePayload) -> ContentViewModel.Tab {
    payload.entryOrigin == .explore ? .explore : .recommend
  }

  /// 卡片可能来自别的账号的推荐，现在的账号看不到推荐页时改到探索。能看详情的账号一定有探索页。
  func targeting(_ visibleTabs: [ContentViewModel.Tab]) -> Self {
    var route = self
    route.targetTab = Self.tab(for: payload)
    if !visibleTabs.contains(route.targetTab) { route.targetTab = .explore }
    return route
  }

  /// 换过账号后导航栈是新的，同一次点击换个编号重新入栈，旧页面的回调就不会结束这次打开。
  func renewed(for visibleTabs: [ContentViewModel.Tab]) -> Self {
    var route = targeting(visibleTabs)
    route.id = UUID()
    return route
  }

  /// `media` 是要打开的详情，跟随“默认打开 TMDB 详情”时可能已经换成 TMDB 条目。
  @MainActor func navigationEntry(for media: MediaInfo) -> ImageNavigationEntry {
    ImageNavigationEntry(
      id: id, route: .media(media), loadingPosterURL: localPosterURL, presentationStyle: .direct)
  }
}

@MainActor
final class TopShelfNavigationRouter: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published private(set) var pendingRoute: PendingTopShelfRoute?
  private let store: TopShelfSharedStore?

  init(store: TopShelfSharedStore? = TopShelfSharedStore.appGroupStore()) {
    self.store = store
  }

  @discardableResult
  func handle(_ url: URL) -> Bool {
    guard let payload = TopShelfDeepLink.payload(from: url),
      let route = PendingTopShelfRoute(payload: payload, localPosterURL: store?.cardImageURL(for: payload))
    else { return false }
    pendingRoute = route
    return true
  }

  func consume(id: UUID) {
    guard pendingRoute?.id == id else { return }
    pendingRoute = nil
  }

  nonisolated static func media(from payload: TopShelfRoutePayload) -> MediaInfo? {
    let media = MediaInfo(
      tmdb_id: payload.tmdbID,
      douban_id: payload.doubanID,
      bangumi_id: payload.bangumiID,
      anilist_id: payload.anilistID,
      imdb_id: payload.imdbID,
      tvdb_id: payload.tvdbID,
      source: payload.source,
      mediaid_prefix: payload.mediaIDPrefix,
      media_id: payload.mediaID,
      title: payload.title,
      type: payload.type,
      year: payload.year,
      season: payload.season,
      poster_path: remotePosterPath(payload.posterPath),
      overview: payload.overview,
      vote_average: payload.voteAverage,
      collection_id: payload.collectionID
    )
    guard media.identity != nil || media.collection_id != nil else { return nil }
    return media
  }

  /// 深链不接受文件地址；本地图片只能由已发布的货架解析。
  nonisolated private static func remotePosterPath(_ path: String?) -> String? {
    guard let path, let url = URL(string: path) else { return nil }
    guard let scheme = url.scheme else { return path }
    return ["http", "https"].contains(scheme.lowercased()) ? path : nil
  }
}

nonisolated enum TopShelfNavigationDisposition: Equatable {
  case wait
  case preview
  case open
  case discard
}

/// 这次点击没有打开详情的原因。
nonisolated enum TopShelfNavigationRejection: String, Equatable, Sendable {
  case detailAccessDenied
  /// 已登录，但连不上服务器，账号资料也没有保存过。
  case accountUnavailable
  /// 一直等不到弹窗关闭，没能打开。
  case timedOut
  /// 订阅/Fork 这类贵弹窗正在呈现：不打断用户工作，也不提示。
  case costlyModal
}

nonisolated enum TopShelfNavigationPolicy {
  /// 只看现在是谁在用：没登录就等他选好账号，登录后按他的权限打开。卡片当初是谁的推荐不影响。
  static func disposition(
    isPreparingStartupSession: Bool, isLoggedIn: Bool, canViewDetails: Bool
  ) -> TopShelfNavigationDisposition {
    guard isLoggedIn else { return .wait }
    // 启动核对完之前权限可能是旧的，先不拒绝。
    guard canViewDetails else { return isPreparingStartupSession ? .wait : .discard }
    return isPreparingStartupSession ? .preview : .open
  }
}

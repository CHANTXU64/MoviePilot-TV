import Combine
import Foundation

nonisolated struct PendingTopShelfRoute: Identifiable, Equatable {
  let id: UUID
  let payload: TopShelfRoutePayload
  let media: MediaInfo
  let localPosterURL: URL?
  let cachedContent: TopShelfCachedContent?

  var targetTab: ContentViewModel.Tab {
    payload.entryOrigin == .explore ? .explore : .recommend
  }

  init?(
    id: UUID = UUID(), payload: TopShelfRoutePayload, localPosterURL: URL? = nil,
    cachedContent: TopShelfCachedContent? = nil
  ) {
    guard let media = TopShelfNavigationRouter.media(from: payload) else { return nil }
    self.id = id
    self.payload = payload
    self.media = media
    self.localPosterURL = localPosterURL
    self.cachedContent = cachedContent
  }

  @MainActor var navigationEntry: ImageNavigationEntry {
    ImageNavigationEntry(
      id: id,
      route: .media(media),
      loadingPosterURL: localPosterURL,
      presentationStyle: .direct,
      cachedContent: cachedContent
    )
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
  func handle(_ url: URL, currentSessionID: String? = nil) -> Bool {
    guard let payload = TopShelfDeepLink.payload(from: url) else { return false }
    // 本地海报和详情缓存按会话号分区：同账号的旧卡片仍然可以打开，但不能把旧会话写下的
    // 完整详情、背景图当成本会话的已准备内容——那样详情页会跳过请求，显示另一个批次的旧数据。
    let reusesLocalCache = currentSessionID == payload.sessionID
    guard
      let route = PendingTopShelfRoute(
        payload: payload,
        localPosterURL: reusesLocalCache ? store?.previewImageURL(for: payload, at: Date()) : nil,
        cachedContent: reusesLocalCache ? store?.cachedContent(for: payload, at: Date()) : nil
      )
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

  /// 深链不接受文件地址；本地海报只能由当前共享快照解析。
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

/// 入口被丢弃的原因。判定集中在 `decision(for:)`，这个值同时决定调用方是否要重建货架，
/// 不只是日志字段（`tabUnavailable`/`loggedOut` 不应去动货架）。
nonisolated enum TopShelfNavigationRejection: String, Equatable, Sendable {
  case loggedOut
  case foreignAccount
  case staleSession
  case tabUnavailable
  case detailAccessDenied
  /// 账号没变，但会话身份变了（权限指纹），且无法干净续接时的兜底原因。
  case sessionReplaced
  /// 订阅/Fork 这类贵弹窗正在呈现：按深链入口的规则放弃，不打断用户工作，也不提示。
  case costlyModal
}

nonisolated struct TopShelfNavigationDecision: Equatable {
  let disposition: TopShelfNavigationDisposition
  let rejection: TopShelfNavigationRejection?
}

nonisolated enum TopShelfNavigationPolicy {
  static func disposition(
    for route: PendingTopShelfRoute,
    isPreparingStartupSession: Bool,
    isLoggedIn: Bool,
    currentSessionID: String,
    currentAccountKey: String? = nil,
    canViewDetails: Bool,
    visibleTabs: [ContentViewModel.Tab]
  ) -> TopShelfNavigationDisposition {
    decision(
      for: route,
      isPreparingStartupSession: isPreparingStartupSession,
      isLoggedIn: isLoggedIn,
      currentSessionID: currentSessionID,
      currentAccountKey: currentAccountKey,
      canViewDetails: canViewDetails,
      visibleTabs: visibleTabs
    ).disposition
  }

  /// 账号边界用稳定 profile key 派生的 `accountKey`，不是每个会话新生成的 `imageNamespace`：
  /// 后者一变（改权限、重登、切服）就会让主屏上所有旧卡片都点不动，而卡片通常比会话活得久。
  /// 旧卡片没有 `accountKey`，仍按会话号判断。
  static func decision(
    for route: PendingTopShelfRoute,
    isPreparingStartupSession: Bool,
    isLoggedIn: Bool,
    currentSessionID: String,
    currentAccountKey: String?,
    canViewDetails: Bool,
    visibleTabs: [ContentViewModel.Tab]
  ) -> TopShelfNavigationDecision {
    guard isLoggedIn else {
      return TopShelfNavigationDecision(disposition: .discard, rejection: .loggedOut)
    }
    guard
      TopShelfAccountKey.matches(
        card: route.payload.accountKey,
        current: currentAccountKey,
        sessionID: route.payload.sessionID,
        currentSessionID: currentSessionID
      )
    else {
      // 令牌有效但用户资料还没恢复：此刻没有账号可判定，不能把卡片当过期消费掉，
      // 否则恢复出同一账号后详情也不会再打开。等启动校验给出账号后再决定。
      if route.payload.accountKey != nil, currentAccountKey == nil, isPreparingStartupSession {
        return TopShelfNavigationDecision(disposition: .wait, rejection: nil)
      }
      let rejection: TopShelfNavigationRejection =
        route.payload.accountKey == nil || currentAccountKey == nil
        ? .staleSession : .foreignAccount
      return TopShelfNavigationDecision(disposition: .discard, rejection: rejection)
    }
    guard canViewDetails, visibleTabs.contains(route.targetTab) else {
      // `.wait` 不是丢弃：目标 Tab 只是启动校验期间还没出现，等条件成熟会重新判定。
      // 拒绝原因只属于 `.discard`，等待中的入口不带原因。
      return TopShelfNavigationDecision(
        disposition: isPreparingStartupSession ? .wait : .discard,
        rejection: isPreparingStartupSession ? nil : (canViewDetails ? .tabUnavailable : .detailAccessDenied)
      )
    }
    return TopShelfNavigationDecision(
      disposition: isPreparingStartupSession ? .preview : .open,
      rejection: nil
    )
  }
}

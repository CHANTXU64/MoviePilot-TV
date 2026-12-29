import SwiftUI

/// 长按菜单里「详情」之外的另一个详情入口：默认打开 TMDB 时给原来源页，
/// 否则沿用原来的 TMDB 详情页。按解析后的主来源判断，插件条目不受辅助豆瓣 ID 影响。
nonisolated enum MediaDetailMenuPolicy {
  /// 快捷订阅与默认详情页使用同一个目标：已有后端确认的 TMDB 目标时不再读原来源预载。
  static func subscriptionTarget(
    for item: MediaInfo,
    confirmedTarget: MediaInfo?
  ) -> MediaInfo {
    confirmedTarget ?? item
  }

  static func alternateDetailSourceTitle(
    for item: MediaInfo,
    defaultOpenTMDBDetail: Bool
  ) -> String? {
    guard defaultOpenTMDBDetail, let source = item.identity?.source else { return nil }
    switch source {
    case "douban": return "豆瓣详情页"
    case "bangumi": return "Bangumi详情页"
    case "anilist": return "AniList详情页"
    default: return nil
    }
  }
}

struct MediaContextMenuItems: View {
  @EnvironmentObject private var apiService: APIService
  let item: MediaInfo
  @ObservedObject var subscriptionHandler: SubscriptionHandler
  @EnvironmentObject var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  // 可选的自定义订阅操作
  var onSubscribe: ((MediaInfo) -> Void)? = nil

  private var canSubscribeMedia: Bool {
    apiService.accessPolicy.canSubscribe(to: subscribeTarget.subscriptionRequestType)
  }

  private var canSearchResources: Bool {
    apiService.accessPolicy.canSearchResources
  }

  private func actionSource() -> MediaActionSource {
    MediaActionSource(coordinator: navigationCoordinator, token: navigationCoordinator.sourceToken())
  }

  private var usesDefaultTMDBDetail: Bool {
    SystemViewModel.shouldDefaultOpenTMDBDetail && apiService.supportsTMDBRecognitionReporting
  }

  private var alternateDetailSourceTitle: String? {
    MediaDetailMenuPolicy.alternateDetailSourceTitle(
      for: item, defaultOpenTMDBDetail: usesDefaultTMDBDetail)
  }

  private var switchedTMDBTarget: MediaInfo? {
    apiService.mediaPreloader.switchedTMDBTarget(for: item)
  }

  private var subscribeTarget: MediaInfo {
    MediaDetailMenuPolicy.subscriptionTarget(
      for: item, confirmedTarget: switchedTMDBTarget)
  }

  var body: some View {
    if apiService.accessPolicy.canViewShares, !item.isCollection, item.type != "音乐", let share = item.subscribeShare {
      // 订阅分享的专属菜单
      Button {
        subscriptionHandler.forkSheetRequest = share
      } label: {
        Label(
          subscriptionHandler.forkCapability.unavailableHint ?? "复用订阅",
          systemImage: AppSymbol.forkSubscription)
      }
      .disabled(!subscriptionHandler.forkCapability.isAvailable)
    }

    if navigationCoordinator.canViewDetails {
      Button {
        // 按默认详情来源打开：豆瓣、Bangumi、AniList 条目先识别 TMDB，识别不到再打开原来源页。
        let sourceToken = navigationCoordinator.sourceToken()
        Task { @MainActor in
          await mediaActionHandler.openMediaDetail(
            item,
            in: navigationCoordinator,
            sourceToken: sourceToken,
            loadingPosterURL: item.imageURLs(using: apiService).poster
          )
        }
      } label: {
        Label("详情", systemImage: AppSymbol.details)
      }
    }

    if !item.isCollection {
      // 默认打开 TMDB 时，长按提供原来源详情页；关闭时仍是 TMDB 详情页。
      if navigationCoordinator.canViewDetails, let alternateDetailSourceTitle {
        Button {
          navigationCoordinator.push(item, loadingPosterURL: item.imageURLs(using: apiService).poster)
        } label: {
          Label(alternateDetailSourceTitle, systemImage: AppSymbol.details)
        }
      } else if navigationCoordinator.canViewDetails, item.canJumpToTMDB {
        // TMDB 详情页：复用 MediaActionHandler 逻辑，点击时实时获取/识别 TMDB ID
        // 不依赖预加载状态，按钮永远可点，避免菜单状态不刷新的问题
        Button {
          let source = actionSource()
          Task {
            // 优先传入预加载的映射目标或 tmdbId，避免重复网络请求；真正需要发识别请求时才开启进度。
            // ⚠️ 此处在 Button 操作中（非 body 渲染），可安全使用 getTask
            let preloadTask = apiService.mediaPreloader.getTask(for: item)
            let preloadedTarget = preloadTask?.tmdbTarget
            let preloadedTmdbId = MediaIdentifier.validNumericIdentifier(preloadTask?.tmdbId)
            let detail = preloadTask?.fullDetail ?? item
            // 和详情页头部同一套目标选择：完整详情的有效编号优先于名称识别结果。
            let targetMedia = MediaDetailView.heroTMDBTargetMedia(detail: detail, card: item)
            let target: MediaInfo?
            if let reused = MediaDetailView.heroPreloadedJumpTarget(
              preloadedTarget: preloadedTarget,
              isBackendConfirmed: preloadTask?.backendConfirmedTMDBTarget != nil,
              targetMedia: targetMedia)
            {
              target = reused
            } else {
              target = await mediaActionHandler.getTMDBJumpTarget(
                for: targetMedia,
                targetTmdbId: preloadedTmdbId,
                mappingMedia: MediaActionHandler.mappingMedia(for: detail, card: item),
                routeSourceSeason: MediaActionHandler.routeSourceSeason(for: detail, card: item),
                source: source
              )
            }
            if let target {
              let images = item.imageURLs(using: apiService)
              navigationCoordinator.push(
                target,
                loadingPosterURL: images.poster,
                sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
                  for: item, using: apiService),
                ifCurrent: source.token
              )
            }
          }
        } label: {
          Label("TMDB详情页", systemImage: AppSymbol.link)
        }
      }

      if canSubscribeMedia, item.type != "音乐" {
        // 显示和点击使用同一份目标与意图，后端复核不依赖详情是否预载。
        let subscribeItem = subscribeTarget
        let mappingSource = switchedTMDBTarget != nil ? item : nil
        let subscribed = subscriptionHandler.isSubscribedForMenu(subscribeItem)
        Button {
          if let onSubscribe = onSubscribe {
            onSubscribe(subscribeItem)
          } else {
            subscriptionHandler.handleSubscribe(
              subscribeItem,
              expectedSubscribed: subscribed,
              movieMappingSource: mappingSource
            )
          }
        } label: {
          if subscribeItem.canDirectlySubscribe, subscribed {
            Label("已订阅", systemImage: AppSymbol.subscribed)
          } else {
            Label(
              subscribeItem.canDirectlySubscribe ? "订阅" : "分季订阅",
              systemImage: subscribeItem.canDirectlySubscribe ? AppSymbol.subscribe : AppSymbol.chooseSeasons)
          }
        }
      }

      if canSearchResources {
        Button {
          let source = actionSource()
          Task { @MainActor in
            if let request = await mediaActionHandler.searchResourcesTargetUsingDefaultSites(
              for: item, source: source
            ) {
              navigationCoordinator.push(request, ifCurrent: source.token)
            }
          }
        } label: {
          Label("搜索资源", systemImage: AppSymbol.search)
        }
        .disabled(!item.hasResourceSearchTarget)
        if SubtitleSearchRequest.supportsSubtitleSearch(item) {
          Button {
            let source = actionSource()
            Task { @MainActor in
              if let request = await mediaActionHandler.subtitleSearchRequestUsingDefaultSites(
                for: item, source: source
              ) {
                navigationCoordinator.push(request, ifCurrent: source.token)
              }
            }
          } label: {
            Label("搜索字幕", systemImage: AppSymbol.searchSubtitles)
          }
          .disabled(!item.hasResourceSearchTarget)
        }
      }
    }
  }
}

struct MediaContextMenu: ViewModifier {
  let item: MediaInfo
  @EnvironmentObject var subscriptionHandler: SubscriptionHandler

  // 可选的自定义订阅操作
  var onSubscribe: ((MediaInfo) -> Void)? = nil

  func body(content: Content) -> some View {
    content
      .compositingGroup()
      .contextMenu {
        MediaContextMenuItems(
          item: item,
          subscriptionHandler: subscriptionHandler,
          onSubscribe: onSubscribe
        )
      }
  }
}

extension View {
  func mediaContextMenu(
    item: MediaInfo,
    onSubscribe: ((MediaInfo) -> Void)? = nil
  ) -> some View {
    self.modifier(
      MediaContextMenu(
        item: item,
        onSubscribe: onSubscribe
      )
    )
  }
}

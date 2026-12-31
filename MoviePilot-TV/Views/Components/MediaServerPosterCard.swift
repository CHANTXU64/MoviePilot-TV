import SwiftUI

/// 媒体服务器条目的海报卡：「最近添加」、每个库的行和库的浏览页共用。
/// 电影总是进入详情。合集打开合集里的内容。
struct MediaServerPosterCard: View {
  /// 卡片海报向服务端请求的缩略宽度，与卡片降采样后实际保留的像素一致。
  static let posterPixelWidth = MediaCard.posterThumbnailMaxWidth(for: MediaCard.defaultPosterSize)

  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.openURL) private var openURL
  @Environment(\.scenePhase) private var scenePhase
  @State private var isFocused = false
  @ObservedObject var viewModel: HomeViewModel
  let item: MediaServerPlayItem
  /// 卡片所在的服务器（建卡片时取）：条目 ID 只在它自己的服务器上有意义。
  let server: String
  let origin: PlaybackServer.Destination?
  let loadsImage: Bool
  /// 不经过详情页直接起播，由所在的行或页面登记退出后焦点交回哪张卡。
  let onPlay: (PlaybackTarget) -> Void
  var library: MediaLibrary? = nil
  private var recognizes: Bool { viewModel.allowsMovieRecognition(item, in: library) }
  /// 打开这个合集；不会出现合集的地方不传。
  var onOpenCollection: (() -> Void)? = nil
  /// 收藏页的卡片才有「取消收藏」。
  var onRemoveFavorite: (() -> Void)? = nil
  var onFocus: ((Bool) -> Void)? = nil
  var isPageActive = true

  private var opensCollection: Bool { item.isCollection && onOpenCollection != nil }

  var body: some View {
    let opensApp = !opensCollection && viewModel.opensMediaServerApp(item, server: server)
    let playsDirectly = !opensCollection && !opensApp && viewModel.playsDirectly(item, server: server)
    let sources = posterSources
    let focus = isFocused && isPageActive && scenePhase == .active && navigationCoordinator.isStackInteractive
      ? LibraryCardFocus(item: item, server: server, origin: origin) : nil
    MediaCard(
      title: item.title,
      posterUrl: sources.primary?.resolveURLs(using: apiService).first,
      posterFallbackUrl: sources.fallback?.resolveURLs(using: apiService).first,
      typeText: item.type,
      ratingText: nil,
      bottomLeftText: item.watchText,
      bottomLeftSecondaryText: onRemoveFavorite != nil && viewModel.mediaLibraryServers.count > 1 ? server : nil,
      source: nil,
      bottomLeftIcon: opensApp ? AppSymbol.openInLibrary : playsDirectly ? AppSymbol.play : nil,
      loadsImage: loadsImage,
      action: {
        if opensCollection {
          onOpenCollection?()
        } else if opensApp {
          openInServerApp()
        } else {
          openDetail()
        }
      },
      onFocus: { focused in
        isFocused = focused
        onFocus?(focused)
      },
      // 媒体服务器上没有封面或读不到时，改用 TMDB 海报。合集不是影片，按名称找只会找错。
      onPosterUnavailable: {
        guard recognizes, !item.isCollection else { return }
        viewModel.loadPosterFallback(for: item, server: server)
      }
    )
    .prepareFocusedFavorite(focus, using: apiService)
    .task(id: focus) {
      guard let focus else { return }
      await viewModel.focusCard(focus.item, server: focus.server, origin: focus.origin, library: library)
    }
    .accessibilityValue(item.watchText ?? "")
    .accessibilityHint(
      opensCollection
        ? "打开合集" : opensApp ? "在媒体服务器 App 中打开" : playsDirectly ? "播放" : "打开详情")
    .compositingGroup()
    .watchMarkMenu(LibraryCardFocus(item: item, server: server, origin: origin), api: apiService,
      active: isPageActive && navigationCoordinator.isStackInteractive) {
      if let onRemoveFavorite {
        RemoveFavoriteButton(action: onRemoveFavorite)
      } else if !item.isCollection {
        MediaFavoriteMenuButton(card: LibraryCardFocus(item: item, server: server, origin: origin))
      }
      // 按下打开的那一种不再重复列出；有详情页的不在这里直接播放，播放从详情页开始。
      // 跳转媒体服务器 App 只在不能应用内播放时发生，这时没有「直接播放」可选，只给详情。
      if opensApp && navigationCoordinator.canViewDetails {
        Button(action: openDetail) {
          Label("详情", systemImage: AppSymbol.details)
        }
      } else if !opensApp && viewModel.canOpenMediaLibrary(item) {
        Button(action: openInServerApp) {
          Label("跳转媒体库", systemImage: AppSymbol.openInLibrary)
        }
      }
      if !item.isCollection {
        if recognizes && navigationCoordinator.canViewDetails {
          LibraryRecognitionButton(viewModel: viewModel, item: item, server: server, origin: origin)
        }
        MediaServerSearchMenuItems(viewModel: viewModel, item: item, server: server, origin: origin)
      }
    }
  }

  /// 卡片显示和进详情占位共用同一份图片来源定义，避免两处各写一遍后漂移。
  private var posterSources: (primary: MediaDetailEntryPosterSource?, fallback: MediaDetailEntryPosterSource?) {
    (
      item.image?.nilIfBlank.map {
        .mediaServer(
          image: $0, useCookies: item.use_cookies?.value, cardPosterPixelWidth: Self.posterPixelWidth)
      },
      recognizes ? viewModel.posterFallbackSource(for: item, server: server) : nil
    )
  }

  /// 期间页面变了（已经进了别的页）就不再推入、不再起播。
  private func openDetail() {
    let navigationSource = navigationCoordinator.sourceToken()
    let actionSource = MediaActionSource(coordinator: navigationCoordinator, token: navigationSource)
    let loadingPosterURL = item.imageURLs(using: apiService).image
    Task {
      switch await viewModel.cardDestination(
        for: item, server: server, origin: origin, using: mediaActionHandler, source: actionSource, library: library)
      {
      case .detail(let target):
        let sources = posterSources
        var entrySources = [sources.primary, sources.fallback].compactMap { $0 }
        if let image = item.image?.nilIfBlank {
          entrySources.append(
            .mediaServer(image: image, useCookies: item.use_cookies?.value, cardPosterPixelWidth: nil))
        }
        navigationCoordinator.push(
          target, loadingPosterURL: loadingPosterURL, sourcePosterSources: entrySources,
          ifCurrent: navigationSource)
      case .libraryMovie(let movie):
        guard navigationCoordinator.isCurrent(navigationSource) else { return }
        navigationCoordinator.push(movie)
      case .play(let target):
        guard navigationCoordinator.isCurrent(navigationSource) else { return }
        onPlay(target)
      case nil:
        break
      }
    }
  }

  private func openInServerApp() {
    viewModel.openMediaItem(item, using: openURL) { message in
      notificationManager.show(message: message, type: .error)
    }
  }
}

struct LibraryRecognitionButton: View {
  @EnvironmentObject private var handler: MediaActionHandler
  @EnvironmentObject private var navigation: ImageNavigationCoordinator
  @EnvironmentObject private var notifications: NotificationManager
  let viewModel: HomeViewModel
  let item: MediaServerPlayItem
  let server: String
  let origin: PlaybackServer.Destination?
  var resume = false

  var body: some View {
    if !viewModel.hasConfirmedLink(for: item, server: server) {
      Button {
        let source = MediaActionSource(coordinator: navigation, token: navigation.sourceToken())
        Task {
          let attempt = handler.beginRecognition(source: source)
          defer { handler.endRecognition(attempt) }
          guard attempt.canPublish else { return }
          do {
            let matched = try await viewModel.recognizeManually(
              item, server: server, origin: origin, resume: resume, attempt: attempt)
            guard attempt.canPublish else { return }
            notifications.show(message: matched ? "已匹配到影视信息" : "未找到匹配的影视信息", type: .info)
          } catch is CancellationError {
            return
          } catch {
            handler.reportRecognitionFailure(attempt)
          }
        }
      } label: {
        Label("识别影视信息", systemImage: AppSymbol.search)
      }
    }
  }
}

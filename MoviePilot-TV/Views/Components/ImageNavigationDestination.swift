import SwiftUI

struct ImageNavigationDestination: View {
  @EnvironmentObject private var apiService: APIService
  let entry: ImageNavigationEntry
  var allowsRequests = true
  var onInitialContentReady: () -> Void = {}
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.topShelfPresentation) private var topShelfPresentation
  /// 目标交接期间跨详情子树存活的焦点宿主：旧头部被替换时先接住焦点，等新页面写回首焦点再撤掉。
  @FocusState private var isDetailHandoffFocused: Bool

  @ViewBuilder
  var body: some View {
    let lifecycle = navigationCoordinator.lifecycle(for: entry)
    let isHandingOff = navigationCoordinator.isHandingOffDetailTarget(entryID: entry.id)
    Group {
      switch entry.route {
      case .media where !navigationCoordinator.canViewDetails,
        .mediaEpisodes where !navigationCoordinator.canViewDetails:
        Text("当前账号没有查看详情的权限")
      case .media(let routeMedia):
        // 默认详情入口确认到 TMDB 后，条目 id 和栈位置不变，只切换当前呈现目标。
        let media = navigationCoordinator.detailTarget(for: entry) ?? routeMedia
        if let collectionID = routeMedia.collection_id {
          CollectionDetailView(
            apiService: apiService,
            title: routeMedia.title ?? "合集详情",
            collectionId: collectionID,
            imageLifecycle: lifecycle,
            suggestionName: routeMedia.suggestionName,
            allowsRequests: allowsRequests,
            previewPosterURL: entry.loadingPosterURL,
            onInitialContentReady: onInitialContentReady
          )
        } else if let preloadTask = navigationCoordinator.preloadTask(for: entry) {
          let handoffPageID = media.id
          MediaDetailContainerView(
            media: media,
            preloadTask: preloadTask,
            routeID: entry.id,
            imageLifecycle: lifecycle,
            presentationStyle: entry.presentationStyle,
            allowsRequests: allowsRequests,
            isAwaitingDetailTarget: navigationCoordinator.isResolvingDetailTarget(
              entryID: entry.id),
            replacedSource: navigationCoordinator.replacedDetailSource(entryID: entry.id),
            onInitialContentReady: onInitialContentReady,
            onEntryFocusReady: {
              navigationCoordinator.detailTargetHandoffDidFocus(
                entryID: entry.id, pageMediaID: handoffPageID)
            }
          )
          // 目标变化时重建详情内容换用目标预载任务；焦点由上面的宿主接住。
          .id(media.id)
        } else {
          // 仅可能发生在 Pop 转场已经完成后，绝不为已移除 route 重建无 owner task。
          Color.clear
        }

      case .person(let person):
        PersonDetailView(
          apiService: apiService,
          person: person,
          imageLifecycle: lifecycle
        )

      case .resourceSearch(let request):
        ResourceResultView(
          apiService: apiService,
          request: request,
          imageLifecycle: lifecycle
        )

      case .subtitleSearch(let request):
        SubtitleResultView(
          apiService: apiService,
          request: request,
          imageLifecycle: lifecycle
        )

      case .subscribeSeason(let request):
        SubscribeSeasonView(
          apiService: apiService,
          mediaInfo: request.mediaInfo,
          initialSeason: request.initialSeason,
          initialEpisodeGroup: request.initialEpisodeGroup,
          seriesSource: request.seriesSource,
          imageLifecycle: lifecycle
        )

      case .mediaEpisodes(let request):
        MediaEpisodeGridView(request: request, imageLifecycle: lifecycle, allowsRequests: allowsRequests)

      case .libraryMovie(let movie):
        LibraryMovieDetailView(
          api: apiService, movie: movie, routeID: entry.id, imageLifecycle: lifecycle, allowsRequests: allowsRequests)
          .onAppear(perform: onInitialContentReady)

      case .mediaLibrary(let request):
        if request.library.isFavorites {
          MediaFavoritesView(apiService: apiService, imageLifecycle: lifecycle)
        } else {
          MediaLibraryBrowseView(apiService: apiService, request: request, imageLifecycle: lifecycle)
        }
      }
    }
    .environment(\.pageImageLifecycle, lifecycle)
    .background {
      if entry.usesDetailDissolve {
        DetailEntryDissolve()
      }
    }
    // Top Shelf 交接在目标页呈现、并且焦点已经进了这一页时才算完成：只看呈现就结束的话，
    // 页面补写焦点之前那几帧焦点还停在 Tab 栏，这时按 Menu 会直接退出 App。首个焦点由页面自己写。
    .background(PresentationReadyAction(
      isEnabled: topShelfPresentation.blocksInteraction
        && topShelfPresentation.routeID == entry.id
        && navigationCoordinator.topEntryID == entry.id
        && navigationCoordinator.isStackInteractive && scenePhase == .active,
      requiresNavigationTop: true,
      contentFocusMatches: true,
      onContentFocus: { topShelfPresentation.didPresent(entry.id) },
      action: {}
    ))
    .overlay(alignment: .center) {
      if isHandingOff {
        Color.clear
          .frame(width: 1, height: 1)
          .focusable()
          .focusEffectDisabled()
          .focused($isDetailHandoffFocused)
          .accessibilityHidden(true)
      }
    }
    .task(id: isHandingOff) {
      guard isHandingOff else {
        isDetailHandoffFocused = false
        return
      }
      // 先让焦点宿主进入层级，再接住正在被替换的详情页焦点。
      await Task.yield()
      guard !Task.isCancelled else { return }
      isDetailHandoffFocused = true
    }
    .onChange(of: isDetailHandoffFocused) { _, focused in
      // 焦点真正落到宿主后才提交换页；来源页自己的获焦回调不会走到这里。
      guard focused else { return }
      navigationCoordinator.detailTargetHandoffHostDidFocus(entryID: entry.id)
    }
    // 每次外部入口都有独立的详情状态与 appearance，重复同一卡片也重新交接焦点。
    .id(entry.id)
  }
}

private struct DetailEntryDissolve: UIViewControllerRepresentable {
  func makeUIViewController(context: UIViewControllerRepresentableContext<Self>) -> Controller { Controller() }
  func updateUIViewController(_ controller: Controller, context: UIViewControllerRepresentableContext<Self>) {}

  final class Controller: UIViewController {
    nonisolated deinit {}
    private var hasAppeared = false

    override func loadView() {
      view = UIView()
      view.isUserInteractionEnabled = false
    }

    override func viewIsAppearing(_ animated: Bool) {
      super.viewIsAppearing(animated)
      guard !hasAppeared else { return }
      hasAppeared = true
      guard !animated, !UIAccessibility.isReduceMotionEnabled,
        let navigationController, let top = navigationController.topViewController,
        view.isDescendant(of: top.view), navigationController.transitionCoordinator == nil
      else { return }
      let fade = CATransition()
      fade.type = .fade
      fade.duration = 0.24
      fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
      navigationController.view.layer.add(fade, forKey: "detailEntryDissolve")
    }
  }
}

import Kingfisher
import SwiftUI

extension EnvironmentValues {
  /// 「其他信息」每次按下只交给当时的首行，由该行选择已挂载的卡片。
  @Entry var detailRowEntryID: UUID? = nil
}

/// 详情页「演员 / 职员」合并行当前展示的分类。
enum MediaDetailCreditKind: String, CaseIterable, Identifiable {
  case cast
  case crew

  var id: String { rawValue }

  var title: String {
    switch self {
    case .cast: return "演员"
    case .crew: return "职员"
    }
  }

  /// 有内容的分类，按「演员、职员」的顺序。
  static func available(hasCast: Bool, hasCrew: Bool) -> [MediaDetailCreditKind] {
    allCases.filter { $0 == .cast ? hasCast : hasCrew }
  }

  /// 实际展示的分类；返回 nil 时整行不渲染。
  ///
  /// 所选分类有内容就展示它。默认的演员没有内容时，要等演员首轮加载结束（确认为空或失败）
  /// 才退到职员：职员随详情同步到达、演员要等网络，不等的话几乎每次进页都会先渲染职员行、
  /// 白白请求一批职员头像，演员一到又换回来。
  static func resolved(
    selected: MediaDetailCreditKind,
    hasCast: Bool,
    hasCrew: Bool,
    isCastSettled: Bool
  ) -> MediaDetailCreditKind? {
    switch selected {
    case .cast:
      if hasCast { return .cast }
      return isCastSettled && hasCrew ? .crew : nil
    case .crew:
      if hasCrew { return .crew }
      return hasCast ? .cast : nil
    }
  }
}

/// 第二页静止时只露模糊层（没有就露占位或底色），清晰层藏起；从子页面返回第二页时也不会先闪一下清晰图。
/// 翻页过渡中清晰层垫在模糊层下面，模糊层跟着外层翻页动画淡入淡出，中途不露占位或底色。
struct MediaDetailBackdropLayers<ClearBackdrop: View, BlurredBackdrop: View>: View {
  let showsBlurredBackdrop: Bool
  let hasBlurredBackdrop: Bool
  @ViewBuilder let clearBackdrop: () -> ClearBackdrop
  @ViewBuilder let blurredBackdrop: () -> BlurredBackdrop

  var body: some View {
    ZStack {
      clearBackdrop()
        .opacity(showsBlurredBackdrop ? 0 : 1)
        .transaction(value: showsBlurredBackdrop) { transaction in
          switch MediaDetailBackgroundPresentation.clearBackdropTransition(
            showsBlurredBackdrop: showsBlurredBackdrop, hasBlurredBackdrop: hasBlurredBackdrop)
          {
          case .followsPage:
            break
          case .hidesAfterBlurredFadeIn:
            guard transaction.animation != nil else { return }
            transaction.animation = .linear(duration: 0.01)
              .delay(MediaDetailView.contentPageBackgroundFadeDuration)
          case .showsImmediately:
            transaction.animation = nil
          }
        }
      blurredBackdrop().opacity(showsBlurredBackdrop ? 1 : 0)
    }
  }
}

private struct MediaDetailBlurredBackdrop: View {
  let image: UIImage?

  var body: some View {
    if let image {
      let size = UIScreen.main.bounds.size
      Image(uiImage: image)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: size.width, height: size.height)
        .clipped()
    }
  }
}

/// 详情首屏的背景：入口海报的固定占位 + 完整详情应用后解码好的 backdrop 大图。
///
/// 占位图来自条目生命周期（跨 `.id(media.id)` 重建不变），首帧同步读；
/// 大图只在完整详情已应用、不在等 TMDB 目标时挂载，解码后从占位淡入一次，并同时撤掉入口压暗。
/// 只有海报（没有 backdrop）或大图失败时，占位就是最终画面；第二页的 320 模糊图仍走
/// `PageImageLifecycle` 的预览，不复用这里的占位。
private struct MediaDetailStableBackgroundLayer: View {
  @EnvironmentObject private var apiService: APIService
  let placeholderImage: UIImage?
  let backdropURL: URL?
  let showingContentPage: Bool
  let hidesBackgroundImage: Bool
  let providesBlurredContentPage: Bool
  let backdropPreview: PageImageLifecycle.BackdropPreview?
  let backdropPresentation: MediaDetailBackdropPresentation
  /// 首屏大图真正显示出来时调用。换图后的旧图不算。
  var onBackdropDisplayed: (() -> Void)? = nil
  var onBackdropFailure: (() -> Void)? = nil

  private var backdropProcessor: any ImageProcessor {
    MediaDetailBackgroundImage.heroDownsamplingProcessor(
      for: UIScreen.main.bounds.size,
      screenScale: UIScreen.main.scale
    )
  }

  private var backdropScaleFactor: CGFloat {
    MediaDetailBackgroundImage.downsampleScale(
      for: UIScreen.main.bounds.size, screenScale: UIScreen.main.scale)
  }

  /// 大图图片 slot 的 key，和第二页的 320 模糊预览对应。
  private var backdropSlotKey: String? {
    guard let backdropURL else { return nil }
    return PageManagedImageView.slotKey(
      url: backdropURL,
      processor: backdropProcessor,
      role: .detailBackdrop,
      skipsMemoryCache: true,
      fadeDuration: MediaDetailView.heroBackdropFadeDuration,
      scaleFactor: backdropScaleFactor, apiService: apiService
    )
  }

  private var currentBlurredBackdrop: UIImage? {
    guard let backdropPreview, backdropPreview.key == backdropSlotKey else { return nil }
    return backdropPreview.image
  }

  private var usesBlurredLayer: Bool {
    providesBlurredContentPage && backdropURL != nil
  }

  private var showsBlurredLayer: Bool {
    MediaDetailBackgroundPresentation.usesBlurredBackdrop(
      showingContentPage: showingContentPage, providesBlurredBackdrop: usesBlurredLayer)
  }

  var body: some View {
    let size = UIScreen.main.bounds.size
    let blurredBackdrop = usesBlurredLayer ? currentBlurredBackdrop : nil
    ZStack {
      if let placeholderImage {
        // 占位一直垫在大图下面：大图失败时不用再补一张，也不会露出黑底。
        Image(uiImage: placeholderImage)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(width: size.width, height: size.height, alignment: .top)
          .clipped()
      }
      MediaDetailBackdropLayers(
        showsBlurredBackdrop: showsBlurredLayer, hasBlurredBackdrop: blurredBackdrop != nil
      ) {
        if let backdropURL {
          PageManagedImage(
            url: backdropURL,
            processor: backdropProcessor,
            isEnabled: true,
            role: .detailBackdrop,
            participatesInPageLifecycle: true,
            skipsMemoryCache: true,
            scaleFactor: backdropScaleFactor,
            fadeDuration: MediaDetailView.heroBackdropFadeDuration,
            onSuccess: { onBackdropDisplayed?() },
            onFailure: { onBackdropFailure?() }
          )
          .frame(width: size.width, height: size.height)
        }
      } blurredBackdrop: {
        MediaDetailBlurredBackdrop(image: blurredBackdrop)
      }
      // 入口压暗跟占位一起出现，大图解码显示时一起撤掉；只有海报时压暗保持为最终画面。
      Color.black
        .opacity(
          MediaDetailBackgroundPresentation.dimOpacity(
            hasPlaceholder: placeholderImage != nil,
            backdrop: backdropPresentation,
            showingContentPage: showingContentPage)
        )
        .animation(.easeInOut(duration: 0.3), value: backdropPresentation)
    }
    .opacity(hidesBackgroundImage ? 0 : 1)
    .animation(.easeInOut(duration: MediaDetailView.contentPageBackgroundFadeDuration), value: showingContentPage)
    .animation(.easeInOut(duration: MediaDetailView.contentPageBackgroundFadeDuration), value: hidesBackgroundImage)
    .ignoresSafeArea()
    .accessibilityHidden(true)
  }
}

/// 占位行上的斜向高光自左向右扫过，代替加载图标传达「正在加载」；
/// 只遮罩在占位形状上，Reduce Motion 时保持静态不扫。
private struct PlaceholderShimmer: ViewModifier {
  /// 失败后停扫，避免「已失败却仍像在加载」。
  var isActive: Bool = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.overlay {
      if !reduceMotion && isActive {
        TimelineView(.animation) { timeline in
          GeometryReader { geo in
            let phase = CGFloat(
              (timeline.date.timeIntervalSinceReferenceDate / 2.0)
                .truncatingRemainder(dividingBy: 1.0)
            )
            LinearGradient(
              colors: [.clear, .white.opacity(0.5), .clear],
              startPoint: .leading,
              endPoint: .trailing
            )
            .rotationEffect(.degrees(18))
            .frame(width: max(geo.size.width * 0.35, 80), height: geo.size.height * 2)
            .offset(
              x: geo.size.width * (phase * 1.8 - 0.6),
              y: -geo.size.height * 0.5
            )
          }
        }
        .mask(content)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
  }
}

nonisolated struct MediaDetailEntryScrollTarget: ScrollTargetBehavior {
  let holdsHeroAtTop: Bool
  let rows: FocusRowTarget

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    if holdsHeroAtTop, context.axes.contains(.vertical) {
      target.rect.origin.y = 0
    }
    // 焦点引擎比 SwiftUI 的页面状态更早知道本次换页方向。
    rows.updateTarget(&target, context: context)
  }
}

/// 纵向滚动只有一个目的地。行名保留到执行时，再根据最新布局决定对齐方式。
nonisolated enum DetailScrollDestination: Hashable {
  case hero
  case content
  case row(String)

  static let pageAnimation = Animation.easeInOut(duration: 0.5)

  /// 翻页和换行共用同一次滚动。首行连标题一起置顶，其余行按行框居中。
  @MainActor func move(
    _ scroll: FocusRowScroll, proxy: ScrollViewProxy, firstRow: String, reduceMotion: Bool
  ) {
    switch self {
    case .hero, .content:
      scroll.move(proxy, to: self, anchor: .top,
        reduceMotion: reduceMotion, animation: Self.pageAnimation)
    case .row(let name):
      let first = name == firstRow
      scroll.move(proxy, to: first ? Self.content : self,
        anchor: first ? .top : .center, reduceMotion: reduceMotion)
    }
  }
}

/// 分季行在加载、空态和海报之间切换时一直存在，但高度和首个可聚焦行可能变化。
nonisolated struct DetailContentLayout: Equatable {
  let rows: [String]
  var seasonHeight: CGFloat?
  var seasonUnavailable = false

  var firstVisibleRow: String {
    rows.first { $0 != "season" || !seasonUnavailable } ?? ""
  }

  /// 横排只挂载锚点附近的卡片。上次停留的卡片仍在时回到它，否则从第一张进入。
  static func entryID<Item: Identifiable>(in items: [Item], anchor: Item.ID?) -> Item.ID? {
    if let anchor, items.contains(where: { $0.id == anchor }) { return anchor }
    return items.first?.id
  }

  func realignment(from old: Self, focusedRow: String?) -> DetailScrollDestination? {
    guard let row = focusedRow, let before = old.rows.firstIndex(of: row), let after = rows.firstIndex(of: row)
    else { return nil }
    let above = rows[..<after]
    if old.rows[..<before] != above || (old.firstVisibleRow == row) != (firstVisibleRow == row) {
      return .row(row)
    }
    // 首行始终对齐页顶，分季占位本身的高度变化不会移动这个锚点。
    guard row != firstVisibleRow, above.contains("season"), let previous = old.seasonHeight, let seasonHeight,
      previous != seasonHeight else { return nil }
    return .row(row)
  }
}

struct MediaDetailView: View {
  @StateObject private var viewModel: MediaDetailViewModel
  @State private var subscriptionHandler: SubscriptionHandler
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @ObservedObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  /// 预加载任务：订阅状态、TMDB 识别、分季信息的唯一数据源
  @ObservedObject var preloadTask: MediaPreloadTask
  /// 第二页首行就绪时回写，避免焦点提前进入尚在布局的内容区。
  @Binding var isContentReady: Bool
  let routeID: UUID
  /// 本页面实例创建时呈现的媒体身份。目标交接会重建详情子树：
  /// 来源页实例保留来源 id，新目标页实例保留目标 id，用它区分“被替换的旧页”和“交接后的新页”。
  let pageMediaID: MediaInfo.ID
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let presentationStyle: MediaDetailPresentationStyle
  let initialEpisodeSeason: Int?

  private var hasResolvedBackground: Bool {
    pageRequestsAllowed && (viewModel.hasAppliedFullDetail || viewModel.isBuiltFromFullDetail)
  }

  /// 首屏大图：完整详情已应用、不在等 TMDB 目标、且最终背景是 backdrop 时才画。
  /// 地址始终取当前已应用详情的 `backgroundUrl`：默认 TMDB 详情回退来源时自然用来源的大图。
  private var heroBackdropURL: URL? {
    guard hasResolvedBackground, !viewModel.isUsingPosterAsBackdrop else { return nil }
    return viewModel.backgroundUrl
  }

  private var finalPosterURLs: [URL] {
    let images = viewModel.detail.imageURLs(using: apiService)
    return MediaDetailPlaceholderImage.urls(primary: images.poster, fallback: images.posterFallback)
  }

  private var backgroundRequest: MediaDetailBackgroundRequest {
    MediaDetailBackgroundRequest(
      configuration: apiService.imageConfigurationIdentity,
      backdropURL: heroBackdropURL,
      posterURLs: finalPosterURLs,
      allowsRequests: pageRequestsAllowed,
      hasResolvedDetail: hasResolvedBackground,
      detailFailed: preloadTask.isDetailFailed
    )
  }

  let allowsRequests: Bool
  /// 页面级请求（详情应用、订阅刷新、豆瓣、来源推荐、站点筛选）是否允许。
  /// 默认详情入口确认 TMDB 目标期间为 false，目标落定后再启动，避免为将被替换的来源页白跑请求。
  let allowsPageRequests: Bool
  /// 默认详情入口正在确认 TMDB 目标。来源页的共享预载可能已经带回来源分季数据；
  /// 头部订阅按钮要保持加载态，目标页重新加载分季时不能出现「加载完又加载」。
  let isAwaitingDetailTarget: Bool
  private let isContentPageLoading: Bool
  /// 播放、直接订阅等头部操作不必等第二页首行。
  private var isEntryLoading: Bool {
    MediaDetailLoadingCover.waitsForHeader(
      contentPageLoading: isContentPageLoading, hasAppliedDetail: viewModel.hasAppliedFullDetail,
      awaitingTarget: isAwaitingDetailTarget, failed: preloadTask.isDetailFailed)
  }
  /// 无障碍值用：详情加载失败后 isEntryLoading 仍为 true（没拿到完整详情），但画面已显示失败，不能再读「加载中」。
  private var isEntryStillLoading: Bool { isEntryLoading && !preloadTask.isDetailFailed }

  private var contentEntry: MediaDetailLoadingCover.ContentEntry {
    MediaDetailLoadingCover.contentEntry(
      headerLoading: isEntryLoading, contentPageLoading: isContentPageLoading,
      allowsRequests: allowsRequests, failed: preloadTask.isDetailFailed)
  }
  let entryStatusMessage: String?
  /// 详情页接到首焦点后回调：目标交接期间由它撤掉跨子树存活的焦点宿主。
  let onEntryFocusReady: () -> Void
  private var pageRequestsAllowed: Bool { allowsRequests && allowsPageRequests }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.openURL) private var openURL
  @State private var showContentPage = false
  @State private var rowScroll = FocusRowScroll()
  @State private var seasonRowHeight: CGFloat?
  @State private var requestsSeasonFocus = false
  #if TESTING
    var seasonFocusChangedForTesting: ((Bool) -> Void)?
  #endif
  /// 进入分季行后保留到回到 Hero，避免重试剧集组或迟到的查询撤掉焦点与季面板。
  @State private var keepsSeasonShelf = false
  /// 这一页替换了刚确认完目标的来源页：首帧照来源页摆跳转按钮（来源页有 TMDB 就摆，豆瓣和来源不摆），
  /// 出现后在一次动画里换成本页的，看起来是 TMDB 按钮原位换成豆瓣或来源、或者淡出。
  @State private var showsReplacedSourceButtons: Bool
  /// 被替换的来源页有没有 TMDB 按钮（和来源页的显示条件一致）。
  @State private var replacedSourceShowsTMDB: Bool
  /// 减弱动态效果时不画过渡这一帧，直接显示本页的按钮。
  private var keepsReplacedSourceButtons: Bool { showsReplacedSourceButtons && !reduceMotion }
  // 跟随当前导航条目的身份。返回同一条目时保留当前翻页行为。
  @State private var didReceiveInitialFocus = false
  /// 第二页开着内存优化：淡掉背景并释放大图。
  private var releasesContentPageBackdrop: Bool { showContentPage && memoryOptimization.isEnabled(using: apiService) }
  /// 从第二页翻回首屏，正在等被释放的大图重新解码。
  private var isRestoringHeroBackdrop: Bool { imageLifecycle.detailBackdropPresentation == .restoring }
  /// 整个背景图层（占位和大图）是否藏起来、只露底色。上面两种情况都藏：
  /// 第二页释放了大图；翻回首屏等大图时也不露占位，免得先闪一下海报再换成大图。
  private var hidesBackgroundImage: Bool { releasesContentPageBackdrop || isRestoringHeroBackdrop }
  private var showsContentPageBase: Bool { showContentPage || isRestoringHeroBackdrop }
  /// TMDB 跳转动作的同步防重入标记；预识别期间沿用原有 disabled 门禁。
  /// TMDB 按钮按下后的识别与跳转；离开页面时取消。
  @State private var tmdbJumpTask: Task<Void, Never>?
  @State private var hasAppeared = false
  @State private var hasRefreshedSubscriptionAfterFullDetail = false
  @State private var didReleaseAfterPop = false

  // 订阅相关 UI 状态（弹窗开关，纯 UI 逻辑）
  @State private var sheetSubscribe: Subscribe?
  @State private var showUnsubscribeConfirm = false
  @State private var unsubscribeConfirmation: MediaDetailViewModel.UnsubscribeConfirmation?
  /// 当前打开的豆瓣短评/影评详情
  @State private var selectedDoubanDiscussion: DoubanDiscussionEntry?
  /// 「演员 / 职员」行选中的分类。默认演员；演员确认为空、退到职员后记成职员，
  /// 之后演员重新加载（如页面重新激活时重试空结果）也不会让这一行消失或被换掉。
  @State private var selectedCreditKind: MediaDetailCreditKind = .cast
  @State private var directorImageAnchorId: Person.ID?
  @State private var actorImageAnchorId: Person.ID?

  @FocusState private var focusedDirectorId: Person.ID?
  @FocusState private var focusedActorId: Person.ID?
  /// 豆瓣区块的焦点：条目 ID，或没有条目时的状态卡 `doubanStatusFocusID`。
  @FocusState private var focusedDiscussionId: String?
  @State private var discussionAnchorId: String?
  @FocusState private var isHeroFocused: Bool
  @FocusState private var isContentFocused: Bool
  @State private var contentFocusRequest: (row: String, id: UUID)?
  /// 第二页当前含焦点的行，取值与 `firstVisibleRow` 相同。
  @FocusState private var focusedContentRow: String?
  enum ButtonField {
    case play, subscribe, search, otherInfo
  }
  @FocusState private var focusedButton: ButtonField?
  @State private var singleSeasonAction: Task<Void, Never>?
  /// Hero 里的辅助按钮，包括收藏、已看标记和预告片。
  ///
  /// 它们不进 `ButtonField`：那个枚举是「首选焦点 / 播放后焦点恢复」的目标集合，TMDB 识别期与
  /// 播放返回都不该把焦点写到这些按钮上。但判断「焦点是否还在头部按钮上」时必须算上它们，
  /// 否则焦点停在这些按钮上时第二页会被误锁。
  enum AuxiliaryHeaderField {
    case playbackOptions, favorite, watchMark, trailer, discSearch, tmdb, douban, source, library
  }
  @State private var trailerSeason: Int?
  @State private var loadedTrailer: TrailerPlan?
  @State private var presentedTrailer: TrailerPlan?

  private var trailerPlan: TrailerPlan? {
    loadedTrailer?.matching(trailerRequest, using: apiService)
  }

  private var trailerRequest: TrailerRequest? {
    guard pageRequestsAllowed, !isEntryLoading, viewModel.hasCheckedTrailerLibrary,
      apiService.playbackAvailability.offers(mediaType: viewModel.detail.type) else { return nil }
    return TrailerRequest(
      media: viewModel.detail, season: trailerSeason,
      target: viewModel.inAppPlaybackTarget ?? viewModel.movieDiscSearchTarget)
  }
  @FocusState private var focusedAuxiliaryHeader: AuxiliaryHeaderField?
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  /// 播放结束后等着把焦点补写回「播放」（见 `playbackFocusReturn`）。
  @State private var playButtonRestore = PlaybackFocusRestore<ButtonField>()
  @State private var showsPlaybackOptions = false
  /// 等面板退场再起播，播放界面不能盖在还没关掉的面板上。
  @State private var afterPlaybackOptions: (() -> Void)?

  /// 音乐走独立订阅链，TV 不提供入口：既不能当电影直接订阅，也不能进分季流程（否则是死按钮）。
  private var canSubscribeMedia: Bool {
    apiService.accessPolicy.canSubscribe(to: viewModel.detail.subscriptionRequestType) && !viewModel.detail.isCollection
      && viewModel.detail.type != "音乐"
  }

  private var canSearchResources: Bool {
    apiService.accessPolicy.canSearchResources
  }

  private var canSearchSubtitles: Bool {
    canSearchResources && SubtitleSearchRequest.supportsSubtitleSearch(viewModel.detail)
      && viewModel.detail.identity != nil
  }

  private var canJumpToTMDB: Bool {
    viewModel.detail.canJumpToTMDB
  }

  private var shouldShowOtherInfo: Bool {
    Self.shouldShowOtherInfo(
      canSubscribeMedia: canSubscribeMedia,
      canSearchResources: canSearchResources
    )
  }

  /// 豆瓣短评/影评的入口条件：后端版本 >= v3.2.1、类型是电影或电视剧。
  /// 豆瓣条目由 ViewModel 在进入详情页后解析（详情自带 → IMDb 直查 → 名称识别），这里只看能否开始。
  /// 条件在请求前后都会重新求值，读不出版本时按「隐藏并不可发请求」处理。
  private var canLoadDoubanDiscussion: Bool {
    viewModel.canLoadDoubanDiscussion
  }

  /// 区块实际是否渲染：已解析到豆瓣条目、设置里没关掉，且至少一类处于加载中、失败或有内容。
  private var showsDoubanDiscussionSection: Bool {
    viewModel.hasDoubanComments && viewModel.isDoubanDiscussionSectionVisible
  }

  private var placesDoubanDiscussionBeforeCredits: Bool {
    DoubanDiscussionAvailability.normalizedMediaType(viewModel.detail.type) == "电视剧"
  }

  private static let doubanStatusFocusID = "douban-discussion-status"
  private static let doubanRowStartID = "douban-discussion-row-start"
  private static let creditsRowStartID = "credits-row-start"
  /// 豆瓣行「正在识别新一季」那颗转圈的直径，不高于同一行的 `.callout` 文字。
  private static let doubanResolveIndicatorSize: CGFloat = 24

  /// 「演员 / 职员」行实际展示的分类；两类都没有时为 nil，整行不渲染。
  private var creditKind: MediaDetailCreditKind? {
    let actors = viewModel.actorsPaginator
    return MediaDetailCreditKind.resolved(
      selected: selectedCreditKind,
      hasCast: !actors.items.isEmpty,
      hasCrew: !viewModel.uniqueDirectors.isEmpty,
      isCastSettled: !actors.isLoading && (actors.hasError || !actors.hasMore)
    )
  }

  private var settlingHeroButtons: Bool {
    presentationStyle == .standard && viewModel.settlingCardStatus && viewModel.displayedPlaybackTarget == nil
  }

  /// 首焦点跟随实际显示的按钮。片源核对只改变按下后的行为。
  private var showsHeaderPlay: Bool {
    viewModel.displayedPlaybackTarget != nil || viewModel.showsPlayButtonPlaceholder || settlingHeroButtons
  }

  private var preferredHeaderFocus: ButtonField {
    Self.headerFocus(
      showsPlay: showsHeaderPlay,
      canSubscribe: canSubscribeMedia, canSearch: canSearchResources)
  }

  static func headerFocus(showsPlay: Bool, canSubscribe: Bool, canSearch: Bool) -> ButtonField {
    if showsPlay { return .play }
    if canSubscribe { return .subscribe }
    return canSearch ? .search : .otherInfo
  }

  /// 第一页 ⇄ 第二页的翻页动画。
  private static let pageTransitionAnimation = DetailScrollDestination.pageAnimation

  /// 第一页显示、焦点又不在头部按钮上（例如停在顶部 Tab 栏）时，第二页的行要退出焦点树。
  ///
  /// 从 Tab 栏下移时，落点是按几何在正下方找最近的可聚焦项：第二页的行横贯整宽，任何 x 都有东西接；
  /// Hero 的按钮只占左侧一串。不挡住的话，Tab 停在这串按钮之外时下移会越过 Hero 直接落到第二页首行，
  /// 再被 `isContentFocused` 当成「要翻页」把整页翻走。挡住后下移只剩头部按钮可落。
  /// 头部按钮有两个焦点来源：`focusedButton` 和 `focusedAuxiliaryHeader`（播放选项、收藏、TMDB、豆瓣、来源条目、跳转媒体库），两个都要算，
  /// 漏一个就会让焦点停在那两个按钮上时下移进不了第二页。
  /// 不用 `isHeroFocused` 判：它挂在不可聚焦的容器上，焦点离开后是否回落没有源码保证。
  private var locksContentPage: Bool {
    isContentPageLoading || (!showContentPage && focusedButton == nil && focusedAuxiliaryHeader == nil)
  }

  /// 标题插入和分类条的焦点转交会触发系统滚动。等本轮提交后只执行最后一次定位。
  private func scheduleScroll(_ destination: DetailScrollDestination, proxy: ScrollViewProxy) {
    rowScroll.schedule {
      guard !imageLifecycle.isRemoved, scenePhase == .active else { return }
      var target = destination
      switch destination {
      case .hero:
        guard !showContentPage, isHeroFocused else { return }
      case .content:
        guard showContentPage, isContentFocused else { return }
        if let row = focusedContentRow, row != firstVisibleRow {
          target = .row(row)
        }
      case .row(let row):
        guard showContentPage, isContentFocused, focusedContentRow == row else { return }
      }
      target.move(rowScroll, proxy: proxy, firstRow: firstVisibleRow, reduceMotion: reduceMotion)
    }
  }

  /// 首行沿用第二页的页顶，其余行登记各自的居中位置。
  /// 定位点放在背景里，不占用行自身的 `id`（剧集行用 `id` 在换剧时重建）。
  private func contentRow<Row: View>(
    _ name: String, @ViewBuilder _ row: () -> Row
  ) -> some View {
    row()
      .environment(\.detailRowEntryID, contentFocusRequest?.row == name ? contentFocusRequest?.id : nil)
      .focused($focusedContentRow, equals: name)
      .background {
        if name != firstVisibleRow {
          rowScroll.pageRowMarker(DetailScrollDestination.row(name))
        }
      }
  }

  private func loadsHorizontalImage<Item: Identifiable>(
    at index: Int,
    in items: [Item],
    anchorID: Item.ID?,
    cardKind: ImageLoadWindow.HorizontalCardKind
  ) -> Bool where Item.ID: Equatable {
    let anchorIndex = anchorID.flatMap { id in
      items.firstIndex(where: { $0.id == id })
    }
    return ImageLoadWindow.containsHorizontalItem(
      at: index,
      itemCount: items.count,
      anchorIndex: anchorIndex,
      cardKind: cardKind,
      usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
    )
  }

  private var seasonPresentation: DetailSeasonPresentation {
    guard shouldShowSeasonSubscriptionSection, !isAwaitingDetailTarget, !requestsSeasonFocus,
      !keepsSeasonShelf, let seasons = preloadTask.seasonViewModel,
      seasons.mediaInfo.identity == viewModel.detail.identity
    else { return .shelf }
    return seasons.detailSeasonPresentation(
      episodeSeasons: viewModel.episodeSeasons,
      awaitingFullSeasonList: !preloadTask.isDetailFailed && viewModel.awaitingFullSeasonList)
  }

  /// 行内容与插入动画共用同一份可见性判断。
  private var showsSeasonRow: Bool { shouldShowSeasonSubscriptionSection && seasonPresentation == .shelf }
  private var showsEpisodesRow: Bool { episodeTMDBID != nil }
  private var showsDoubanDiscussionRow: Bool { showsDoubanDiscussionSection }
  private var showsCreditsRow: Bool { creditKind != nil }
  private var showsDoubanRecommendationsRow: Bool {
    viewModel.hasDoubanRecommendations
      && DetailMediaShelf.shows(viewModel.doubanRecommendPaginator)
  }
  private var showsSourceRecommendationsRow: Bool {
    viewModel.hasSourceRecommendations
      && DetailMediaShelf.shows(viewModel.sourceRecommendPaginator)
  }
  private var showsRecommendationsRow: Bool {
    DetailMediaShelf.shows(viewModel.recommendPaginator)
  }
  private var showsSimilarRow: Bool {
    DetailMediaShelf.shows(viewModel.similarPaginator)
  }

  /// 顺序与渲染一致。插入动画只看行的增删，焦点定位还要考虑分季行的实际布局。
  private var contentLayout: DetailContentLayout {
    var rows: [String] = []
    if showsSeasonRow { rows.append("season") }
    if showsEpisodesRow { rows.append("episodes") }
    if placesDoubanDiscussionBeforeCredits && showsDoubanDiscussionRow { rows.append("doubanDiscussion") }
    if showsCreditsRow { rows.append("credits") }
    if !placesDoubanDiscussionBeforeCredits && showsDoubanDiscussionRow { rows.append("doubanDiscussion") }
    if showsDoubanRecommendationsRow { rows.append("doubanRecommendations") }
    if showsSourceRecommendationsRow { rows.append("sourceRecommendations") }
    if showsRecommendationsRow { rows.append("recommendations") }
    if showsSimilarRow { rows.append("similar") }
    return DetailContentLayout(
      rows: rows, seasonHeight: seasonRowHeight, seasonUnavailable: seasonIsPlaceholder)
  }

  private var seasonIsPlaceholder: Bool {
    guard showsSeasonRow else { return true }
    if (requestsSeasonFocus || focusedContentRow == "season") && isSeasonInformationUnavailable { return false }
    return preloadTask.seasonViewModel?.seasonShelfHasFocusTarget(showsHeader: showContentPage) != true
  }

  private var firstVisibleRow: String {
    contentLayout.firstVisibleRow
  }

  private var episodeTMDBID: Int? {
    MediaDetailEpisodeSeasons.tmdbID(for: viewModel.detail)
  }

  private var seasonInfoCount: Int? {
    preloadTask.seasonViewModel?.seasonInfos.count
  }

  private var hasSeasonLoadError: Bool {
    preloadTask.seasonViewModel?.hasSeasonLoadError == true
  }

  private var isSeasonLoading: Bool {
    preloadTask.seasonViewModel?.isLoading == true
  }

  private var shouldShowSeasonSubscriptionSection: Bool {
    Self.shouldShowSeasonSubscriptionSection(canSubscribeMedia: canSubscribeMedia, detail: viewModel.detail)
  }

  private var isSeasonInformationUnavailable: Bool {
    Self.isSeasonInformationUnavailable(
      canSubscribeMedia: canSubscribeMedia,
      detail: viewModel.detail,
      isSeasonDataLoaded: preloadTask.isSeasonDataLoaded,
      seasonCount: seasonInfoCount,
      hasSeasonLoadError: hasSeasonLoadError,
      isSeasonLoading: isSeasonLoading
    )
  }

  private var isSubscribed: Bool {
    if let number = seasonPresentation.singleSeason?.season_number {
      return preloadTask.seasonViewModel?.isSeasonSubscribed(number) == true
    }
    return viewModel.isSubscribed
  }

  struct SubscriptionLabel: Equatable {
    let title: String
    let icon: String
    var loading = false
    var value = ""
  }

  /// 订阅类型、分季快照和剧集组并行加载，确定操作前始终显示同一个标签。
  private var subscriptionLabel: SubscriptionLabel {
    let detail = viewModel.detail
    let waiting = Self.headerSubscribeShowsLoadingIcon(
      isDirect: detail.canDirectlySubscribe,
      isEntryLoading: isEntryLoading,
      isAwaitingDetailTarget: isAwaitingDetailTarget,
      isDirectSubscriptionStatusPending: preloadTask.isDirectSubscriptionStatusPending || awaitsMovieLibrary,
      isSeasonLoading: isSeasonLoading,
      isSeasonDataLoaded: preloadTask.isSeasonDataLoaded,
      hasSeasonLoadError: hasSeasonLoadError,
      isDetailFailed: preloadTask.isDetailFailed
    )
    return Self.subscriptionLabel(
      detail: detail, presentation: seasonPresentation, seasons: preloadTask.seasonViewModel,
      simplifySingleSeason: apiService.accountData.bool(for: .simplifySingleSeason),
      subscribed: isSubscribed, resolving: waiting, unsubscribing: viewModel.isUnsubscribing,
      unavailable: isSeasonInformationUnavailable, contentEntryLoading: contentEntry == .loading,
      upgradesMovie: viewModel.offersMovieUpgrade)
  }

  /// 已订阅的电影写「已订阅」，不用等入库结果。
  private var awaitsMovieLibrary: Bool { !isSubscribed && viewModel.awaitsMovieLibrary }

  static func subscriptionLabel(
    detail: MediaInfo, presentation: DetailSeasonPresentation, seasons: SubscribeSeasonViewModel?,
    simplifySingleSeason: Bool,
    subscribed: Bool, resolving: Bool, unsubscribing: Bool = false, unavailable: Bool = false,
    contentEntryLoading: Bool = false, upgradesMovie: Bool = false
  ) -> SubscriptionLabel {
    if detail.canDirectlySubscribe && unsubscribing {
      return SubscriptionLabel(title: "取消订阅中", icon: AppSymbol.subscribed, loading: true)
    }
    if resolving || presentation == .checking {
      // 关闭简化时，电视剧从卡片阶段就能确定需要选季。
      let title = detail.type == "电视剧" && !simplifySingleSeason ? "分季订阅" : "订阅"
      return SubscriptionLabel(title: title, icon: AppSymbol.subscribe, loading: true)
    }
    // 和表单默认选的订阅方式一致：已经入库的写「洗版」。
    let upgrades = presentation.singleSeason?.subscriptionSeason
      .map { seasons?.isSeasonFullyAvailable($0) == true } ?? upgradesMovie
    let title = headerSubscribeButtonTitle(
      isSubscribed: subscribed, detail: detail, seasonPresentation: presentation, upgrades: upgrades)
    let icon = subscribed ? AppSymbol.subscribed : upgrades ? AppSymbol.bestVersion : AppSymbol.subscribe
    if detail.canDirectlySubscribe { return SubscriptionLabel(title: title, icon: icon) }
    if let season = presentation.singleSeason, let number = season.subscriptionSeason, let seasons {
      let name = SeasonDisplayFormatter.name(seasonNumber: number, rawName: season.name)
      let busy = seasons.isSeasonSubscribing(number)
      if seasons.isSeasonCancellingTrial(number) {
        return SubscriptionLabel(title: "取消试看中", icon: AppSymbol.subscriptionTrial, loading: true, value: name)
      }
      if seasons.isSeasonHeldByEpisodeTrial(number) {
        return SubscriptionLabel(title: "试看中", icon: AppSymbol.subscriptionTrial, loading: busy, value: name)
      }
      if !seasons.hasSubscriptionSnapshot {
        return SubscriptionLabel(title: "重试订阅状态", icon: AppSymbol.retry, loading: busy, value: "订阅状态加载失败")
      }
      return SubscriptionLabel(title: title, icon: icon, loading: busy, value: name)
    }
    if contentEntryLoading {
      return SubscriptionLabel(title: title, icon: AppSymbol.subscribe, loading: true)
    }
    if seasons?.hasSeasonLoadError == true {
      return SubscriptionLabel(title: title, icon: AppSymbol.warning, value: "分季信息加载失败")
    }
    if unavailable {
      return SubscriptionLabel(title: title, icon: AppSymbol.info, value: "暂无分季信息")
    }
    return SubscriptionLabel(title: title, icon: AppSymbol.subscribe)
  }

  private var heroPlayLabel: HeroPlayLabel? {
    Self.heroPlayLabel(
      isReady: viewModel.isPlayLabelReady || (viewModel.inAppPlaybackTarget == nil && viewModel.movieDisc != nil),
      seriesAction: viewModel.seriesPlayAction,
      movieProgress: viewModel.movieProgress, resumesMovie: viewModel.movieWatchState?.resumes == true
    )
  }

  /// Hero 右列「主演 / 导演」的内容 key：分页补位晚到时用它触发一次淡入，而不是直接跳变。
  private var heroCreditsAnimationKey: String {
    let actors = viewModel.heroTopActors.map { "a:\($0.id):\($0.name ?? "")" }.joined(separator: "|")
    let staff = viewModel.heroTopStaff.map {
      "s:\($0.id):\($0.job):\($0.names.joined(separator: ","))"
    }.joined(separator: "|")
    return actors + "#" + staff
  }

  /// 按钮行里会在加载后改变的内容：播放、跳转媒体库按钮出现，播放写上文字，订阅状态变化，
  /// 以及替换来源页后跳转按钮换成本页的。变化时其余按钮平滑让位。
  private var heroButtonsAnimationKey: HeroButtonsAnimationKey {
    HeroButtonsAnimationKey(
      showsPlay: showsHeaderPlay,
      showsTrailer: trailerPlan != nil,
      playLabel: heroPlayLabel,
      showsFavorite: heroFavorite != nil,
      showsLibraryApp: viewModel.libraryJumpState != .hidden,
      showsDouban: viewModel.doubanJumpButtonState != .hidden,
      showsSource: viewModel.sourceJumpTarget != nil,
      subscriptionTitle: subscriptionLabel.title,
      showsReplacedSourceButtons: keepsReplacedSourceButtons
    )
  }

  init(
    apiService: APIService,
    detail: MediaInfo,
    routeMedia: MediaInfo? = nil,
    libraryItemHint: MediaServerItemRef? = nil,
    libraryJumpSnapshot: LibraryJumpSnapshot? = nil,
    tmdbRouteOrigin: TMDBRouteOrigin? = nil,
    initialEpisodeSeason: Int? = nil,
    preloadTask: MediaPreloadTask, isContentReady: Binding<Bool>,
    routeID: UUID,
    pageMediaID: MediaInfo.ID,
    imageLifecycle: PageImageLifecycle,
    presentationStyle: MediaDetailPresentationStyle = .standard,
    allowsRequests: Bool = true,
    allowsPageRequests: Bool = true,
    isAwaitingDetailTarget: Bool = false,
    replacedSource: MediaInfo? = nil,
    isEntryLoading: Bool = false,
    entryStatusMessage: String? = nil,
    onEntryFocusReady: @escaping () -> Void = {}
  ) {
    self.apiService = apiService
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    let vm = MediaDetailViewModel(
      detail: detail,
      routeMedia: routeMedia,
      apiService: apiService,
      libraryItemHint: libraryItemHint,
      libraryJumpSnapshot: libraryJumpSnapshot,
      allowsLibraryJump: false)
    vm.setTMDBRouteOrigin(tmdbRouteOrigin)
    vm.preloadTask = preloadTask
    // 页面创建时传入的就是完整详情（焦点预载命中）、又不在等 TMDB 目标：首帧直接放行大图。
    if !isAwaitingDetailTarget, preloadTask.fullDetail?.id == detail.id {
      vm.markBuiltFromFullDetail()
    }
    _viewModel = StateObject(wrappedValue: vm)
    self.preloadTask = preloadTask
    _isContentReady = isContentReady
    self.routeID = routeID
    self.pageMediaID = pageMediaID
    self.imageLifecycle = imageLifecycle
    self.initialEpisodeSeason = initialEpisodeSeason
    _trailerSeason = State(initialValue: initialEpisodeSeason
      ?? MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: routeMedia ?? detail))
    self.presentationStyle = presentationStyle
    self.isContentPageLoading = isEntryLoading
    self.entryStatusMessage = entryStatusMessage
    self.onEntryFocusReady = onEntryFocusReady
    self.allowsRequests = allowsRequests
    self.allowsPageRequests = allowsPageRequests
    self.isAwaitingDetailTarget = isAwaitingDetailTarget
    _showsReplacedSourceButtons = State(initialValue: replacedSource != nil)
    _replacedSourceShowsTMDB = State(initialValue: replacedSource?.canJumpToTMDB == true)
  }

  nonisolated static let contentPageBackgroundFadeDuration: TimeInterval = 0.4
  nonisolated static let heroBackdropFadeDuration: TimeInterval = 0.5

  var body: some View {
    let backgroundColor = Color(white: 0.1)
    let background = backgroundRequest

    ZStack {
      backgroundColor
        .ignoresSafeArea()

      // 第二页露出底色时（内存优化淡掉背景图，或模糊图未就绪）用全 App 统一的背景。
      // 首屏仍是纯色底，和底部渐隐衔接。
      AppBackground()
        .opacity(showsContentPageBase ? 1 : 0)
        .animation(
          .easeInOut(duration: Self.contentPageBackgroundFadeDuration),
          value: showsContentPageBase
        )

      // 首屏只有两层：入口海报的固定 320 模糊占位，和完整详情应用后解码好的 backdrop 大图。
      // 占位存在条目生命周期上，目标交接重建详情子树也不换；大图只在这里升级一次。
      MediaDetailStableBackgroundLayer(
        placeholderImage: imageLifecycle.detailPlaceholder,
        backdropURL: background.backdrop.url,
        showingContentPage: showContentPage,
        hidesBackgroundImage: hidesBackgroundImage,
        providesBlurredContentPage: !memoryOptimization.isEnabled(using: apiService),
        backdropPreview: imageLifecycle.currentBackdropPreview,
        backdropPresentation: imageLifecycle.detailBackdropPresentation,
        onBackdropDisplayed: { imageLifecycle.detailBackdropDidDisplay(for: background.backdrop) },
        onBackdropFailure: { imageLifecycle.detailBackdropDidFail(for: background.backdrop) }
      )
      .transition(.opacity)

      backgroundColor
        .opacity(showContentPage && !hidesBackgroundImage ? 0.5 : 0)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(
          .easeInOut(duration: Self.contentPageBackgroundFadeDuration),
          value: showContentPage
        )
        .animation(
          .easeInOut(duration: Self.contentPageBackgroundFadeDuration),
          value: hidesBackgroundImage
        )

      // 首屏动态阴影
      ZStack {
        // 1. 顶部很淡的阴影（左边长一点，右边短一点）
        LinearGradient(
          gradient: Gradient(colors: [.black.opacity(0.2), .black.opacity(0.05), .clear]),
          startPoint: .top,
          endPoint: UnitPoint(x: 0.5, y: 0.1)
        )
        LinearGradient(
          gradient: Gradient(colors: [.black.opacity(0.2), .black.opacity(0.15), .clear]),
          startPoint: .topLeading,
          endPoint: UnitPoint(x: 0.4, y: 0.4)
        )

        // 2. 左下角 1/4 圆形的阴影
        RadialGradient(
          gradient: Gradient(colors: [.black.opacity(0.5), .black.opacity(0.35), .clear]),
          center: .bottomLeading,
          startRadius: 0,
          endRadius: UIScreen.main.bounds.width * 0.5
        )

        // 3. 底部渐变：很黑 -> 到演员变浅 -> 延伸到中心
        LinearGradient(
          gradient: Gradient(stops: [
            .init(color: backgroundColor.opacity(1.0), location: 0.0),
            .init(color: backgroundColor.opacity(0.8), location: 0.1),
            .init(color: backgroundColor.opacity(0.5), location: 0.2),
            .init(color: backgroundColor.opacity(0.25), location: 0.3),
            .init(color: backgroundColor.opacity(0.15), location: 0.4),
            .init(color: backgroundColor.opacity(0.07), location: 0.5),
            .init(color: backgroundColor.opacity(0.02), location: 0.6),
            .init(color: backgroundColor.opacity(0), location: 0.7),
          ]),
          startPoint: .bottom,
          endPoint: .top
        )
      }
      .ignoresSafeArea()
      .opacity(showContentPage ? 0 : 1)
      .animation(
        .easeInOut(duration: Self.contentPageBackgroundFadeDuration),
        value: showContentPage
      )

      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            heroSection(scrollProxy: proxy)
              .background { rowScroll.pageMarker(DetailScrollDestination.hero) }

            VStack(alignment: .leading, spacing: 30) {
              // Centered media title — only visible on second page
              if showContentPage {
                Text(viewModel.detail.cleanedTitle ?? "")
                  .font(.title2.bold())
                  .frame(maxWidth: .infinity, alignment: .center)
                  .padding(.bottom, 10)
                  .transition(.opacity)
              }

              // 第二页等完整详情应用后再挂载，避免剧集行用卡片数据提前查询。
              if viewModel.hasAppliedFullDetail {
                // 至少已有一行时再挂载行容器：第一行到达（例如冷加载电影的演员行）直接显示，
                // 避免第一页底部露出的那一截先空等前 40%；已有行后再晚到新行才触发让位和延迟淡入。
                let layout = contentLayout
                if !layout.rows.isEmpty {
                  let collapseSeason = !showsSeasonRow || (!showContentPage && layout.seasonUnavailable)
                  VStack(alignment: .leading, spacing: collapseSeason ? 0 : 30) {
                    if showsSeasonRow {
                      contentRow("season") { seasonSubscriptionSection(collapsed: collapseSeason) }
                        .onGeometryChange(for: CGFloat?.self) { [showContentPage] geometry in
                          showContentPage ? geometry.size.height.rounded() : nil
                        } action: { height in
                          seasonRowHeight = height
                        }
                    }
                    VStack(alignment: .leading, spacing: 30) {
                      if let episodeTMDBID {
                        contentRow("episodes") {
                          MediaDetailEpisodesView(
                            media: viewModel.detail,
                            tmdbID: episodeTMDBID,
                            subscriptionSeasons: shouldShowSeasonSubscriptionSection
                              ? preloadTask.seasonViewModel : nil,
                            playback: viewModel.episodePlayback,
                            initialSeason: initialEpisodeSeason,
                            rowHint: viewModel.episodeRowHint,
                            panelRequest: viewModel.episodePanelRequest,
                            defaultSeasons: viewModel.episodeSeasons,
                            onDefaultSeasonsLoaded: { viewModel.receivedEpisodeSeasons($0, tmdbID: episodeTMDBID) },
                            seriesSource: viewModel.favoriteSeriesSource,
                            allowsRequests: allowsRequests,
                            isContentVisible: showContentPage,
                            showsHeader: showContentPage || firstVisibleRow != "episodes",
                            onExpand: { navigationCoordinator.push($0) },
                            onSeasonChange: {
                              trailerSeason = $0
                              viewModel.doubanSeasonDidChange($0, allowsRequests: allowsRequests)
                            },
                            onCannotReportSeasonChange: {
                              viewModel.episodeRowCannotReportSeasonDidChange($0, tmdbID: episodeTMDBID)
                            }
                          )
                          .id(episodeTMDBID)
                        }
                        .rowInsertion()
                      }
                      if placesDoubanDiscussionBeforeCredits {
                        contentRow("doubanDiscussion") { doubanDiscussionSection }
                      }
                      contentRow("credits") { creditsSection }
                      if !placesDoubanDiscussionBeforeCredits {
                        contentRow("doubanDiscussion") { doubanDiscussionSection }
                      }
                      contentRow("doubanRecommendations") { doubanRecommendationsSection }
                      contentRow("sourceRecommendations") { sourceRecommendationsSection }
                      contentRow("recommendations") { recommendationsSection }
                      contentRow("similar") { similarSection }
                    }
                  }
                  .disabled(isEntryLoading || locksContentPage)
                  .accessibilityHidden(isEntryLoading || locksContentPage)
                  // 后到的行（豆瓣评论、演员、推荐等）插进来时让下面的行平滑让位。
                  // 挂在行容器上：插入和让位在同一个子树里，也和外层 0.5s 翻页动画分层。
                  .rowInsertionAnimation(RowInsertionKey(rows: Set(layout.rows)))
                  .onChange(of: layout) { old, new in
                    guard showContentPage, isContentFocused,
                      let target = new.realignment(from: old, focusedRow: focusedContentRow)
                    else { return }
                    scheduleScroll(target, proxy: proxy)
                  }
                }
              }
            }
            // tvOS 会把聚焦控件保持在离滚动区顶部约 180pt 以外。60pt 时首行可聚焦标题（胶囊、
            // 分季的剧集组按钮）离顶部不到 180pt，焦点从卡片移上去会再滚几 pt；实测 72pt 起不再滚。
            .padding(.top, showContentPage ? 72 : 0)
            .padding(.bottom, 80)
            // 第二页至少一屏高，保证能滚到第二页顶部；内容更长时末尾就是滚动区末尾，不再多留空白。
            .frame(minHeight: UIScreen.main.bounds.height, alignment: .top)
            .background { rowScroll.pageMarker(DetailScrollDestination.content) }
            .focused($isContentFocused)
            .animation(reduceMotion ? nil : Self.pageTransitionAnimation, value: showContentPage)
            .onChange(of: isHeroFocused) { _, focused in
              guard focused else { return }
              didReceiveInitialFocus = true
              keepsSeasonShelf = false
              imageLifecycle.setDetailBackdropVisible(true)
              withAnimation(reduceMotion ? nil : Self.pageTransitionAnimation) {
                showContentPage = false
              }
              scheduleScroll(.hero, proxy: proxy)
            }
            .onChange(of: isContentFocused) { _, focused in
              guard focused, !showContentPage else { return }
              didReceiveInitialFocus = true
              withAnimation(reduceMotion ? nil : Self.pageTransitionAnimation) {
                showContentPage = true
              }
              scheduleScroll(.content, proxy: proxy)
            }
            // 只处理焦点在第二页内换行。焦点从页外进来（Hero 下移、返回、关掉弹窗、回到 App）时不滚：
            // 翻页有自己的滚动；其余几种焦点回到原来的位置，页面也该留在原处，不在转场中途另起滚动。
            .onChange(of: focusedContentRow) { oldRow, row in
              if row == "season" { keepsSeasonShelf = true }
              guard showContentPage, oldRow != nil, let row else { return }
              scheduleScroll(.row(row), proxy: proxy)
            }
          }
          .trackingFocusPages(rowScroll)
        }
        // 头部按钮之间横移时仍停在页顶，换页和换行由本轮焦点的目标决定。
        .scrollTargetBehavior(MediaDetailEntryScrollTarget(
          holdsHeroAtTop: (presentationStyle == .standard && !didReceiveInitialFocus)
            || (!showContentPage && !isContentFocused),
          rows: rowScroll.behavior
        ))
        .onScrollPhaseChange { _, phase in rowScroll.phaseChanged(phase) }
      }
    }
    .disabled(!allowsRequests && presentationStyle == .standard)
    .environment(\.pageImageLifecycle, imageLifecycle)
    .onChange(of: apiService.imageConfigurationIdentity) { _, _ in
      guard allowsRequests else { return }
      viewModel.refreshBackgroundForImageConfiguration()
    }
    .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
      if pageRequestsAllowed, source != .unavailable { Task { await viewModel.siteFilter.loadSites() } }
    }
    .onChange(of: background, initial: true) { _, request in
      imageLifecycle.updateDetailBackground(request)
    }
    .background {
      if viewModel.hasAppliedFullDetail, shouldShowSeasonSubscriptionSection, let seasons = preloadTask.seasonViewModel {
        SeasonSubscriptionPresentation(
          viewModel: seasons,
          allowsEpisodeGroupRequests: allowsRequests
            && (!preloadTask.preloadsEpisodeGroups || seasons.episodeGroupCatalog.loadRequest > 0))
      }
    }
    .environmentObject(subscriptionHandler)
    .ignoresSafeArea()
    .onDisappear {
      rowScroll.reset()
      cancelHeaderSubscriptionActions()
      requestsSeasonFocus = false
      tmdbJumpTask?.cancel()
      handleRouteRemovalIfNeeded()
    }
    .onAppear {
      handleRouteRemovalIfNeeded()
    }
    .onChange(of: isEntryLoading) { _, loading in
      guard !loading else { return }
      // 揭示后通知 VoiceOver 内容已更新；standard 模式初始焦点兜底补到首个可用按钮。
      // direct 模式的首个焦点由下方 `PresentationReadyAction` 等转场结束再写，这里不写，避免写入被丢弃或触发滚动。
      UIAccessibility.post(notification: .announcement, argument: "详情已加载")
      if presentationStyle == .standard, !didReceiveInitialFocus, focusedButton == nil,
        focusedAuxiliaryHeader == nil, !isContentFocused {
        focusedButton = preferredHeaderFocus
      }
    }
    .task(id: releasesContentPageBackdrop) {
      if releasesContentPageBackdrop {
        try? await Task.sleep(for: .seconds(Self.contentPageBackgroundFadeDuration))
      }
      guard !Task.isCancelled else { return }
      imageLifecycle.setDetailBackdropVisible(!releasesContentPageBackdrop)
    }
    .onChange(of: imageLifecycle.keepsDetailBackdrop, initial: true) { _, keepsBackground in
      apiService.mediaPreloader.setHeroPresented(
        keepsBackground && !imageLifecycle.isRemoved,
        for: viewModel.detail,
        owner: routeID,
        size: UIScreen.main.bounds.size
      )
    }
    .onChange(of: imageLifecycle.isRemoved) { _, removed in
      if removed {
        handleRouteRemovalIfNeeded()
      }
    }
    .task(id: allowsRequests) {
      guard allowsRequests, !imageLifecycle.isRemoved else { return }
      if presentationStyle == .standard, !hasAppeared, !didReceiveInitialFocus,
        navigationCoordinator.topEntryID == routeID {
        hasAppeared = true
        focusedButton = preferredHeaderFocus
      }
      await viewModel.settleCardStatus()
    }
    .onChange(of: settlingHeroButtons) { _, checking in
      if !checking, !showsHeaderPlay, focusedButton == .play, navigationCoordinator.topEntryID == routeID {
        focusedButton = preferredHeaderFocus
      }
    }
    .task(id: pageRequestsAllowed) {
      guard pageRequestsAllowed else { return }
      // 会话准备好之前剧集行就报了季号、或完整详情早已应用时，立即补一次解析，不等下方站点和空区刷新。
      viewModel.loadDoubanDiscussionIfNeeded()
      viewModel.loadSourceRecommendationsIfNeeded()
      // 如果 fullDetail 已经就绪（预加载命中），立即应用（网络加载自动在后台启动）
      hasRefreshedSubscriptionAfterFullDetail = await Self.applyReadyPreloadedDetail(
        from: preloadTask,
        to: viewModel,
        hasRefreshedSubscription: hasRefreshedSubscriptionAfterFullDetail,
        requiresBackgroundReady: presentationStyle.usesLoadingTransition
      )
      if presentationStyle == .direct, preloadTask.fullDetail != nil {
        isContentReady = true
      }
      // 刚应用完完整详情或版本等条件晚到时补发一次（已启动时内部幂等跳过）。
      viewModel.loadDoubanDiscussionIfNeeded()
      viewModel.loadSourceRecommendationsIfNeeded()
      if canSearchResources {
        await viewModel.siteFilter.loadSites()
      }
      // 重新激活时自动恢复成功空终态的推荐/相似/演员区域
      await viewModel.refreshSuccessEmptySections()
    }
    .task(id: pageRequestsAllowed) {
      guard pageRequestsAllowed else { return }
      await Self.runActiveSubscriptionRefreshLoop {
        guard Self.shouldRefreshActiveSubscriptionStatus(
          preloadTask: preloadTask,
          viewModel: viewModel
        ) else {
          return
        }
        await viewModel.refreshSubscriptionStatus()
      }
    }
    #if TESTING
    .onChange(of: requestsSeasonFocus) { _, requested in
      seasonFocusChangedForTesting?(requested)
    }
    #endif
    .onChange(of: focusedButton) { _, value in
      if value != .subscribe {
        if value != nil { keepsSeasonShelf = false }
        requestsSeasonFocus = false
        cancelHeaderSubscriptionActions()
      }
      if value != nil {
        onEntryFocusReady()
      }
    }
    .onChange(of: focusedAuxiliaryHeader) { _, value in
      if value != nil {
        keepsSeasonShelf = false
        onEntryFocusReady()
      }
    }
    .onChange(of: isContentFocused) { _, focused in
      if focused {
        onEntryFocusReady()
      }
    }
    // 详情最终失败：结束仍在等待的占位。目标页还在确认 TMDB 目标时，来源页失败不代表目标失败，不能提前收起；
    // 确认结束、原位回到来源页（页面不重建）时按当时的失败状态补上。页面出现时失败已经发生也补一次。
    .onChange(
      of: Self.shouldEndPlaceholdersOnDetailFailure(
        isDetailFailed: preloadTask.isDetailFailed, isAwaitingDetailTarget: isAwaitingDetailTarget),
      initial: true
    ) { _, shouldEnd in
      guard shouldEnd else { return }
      viewModel.detailLoadDidFail()
    }
    .onChange(of: scenePhase) { _, phase in
      guard pageRequestsAllowed else { return }
      Task { @MainActor in
        await Self.refreshActiveSubscriptionStatusOnSceneActivation(
          scenePhase: phase,
          refreshUnsubscribedMovie: { viewModel.refreshMovieLibraryForSubscription() },
          shouldRefresh: {
            Self.shouldRefreshActiveSubscriptionStatus(
              preloadTask: preloadTask,
              viewModel: viewModel
            )
          },
          refresh: {
            await viewModel.refreshSubscriptionStatus()
          }
        )
      }
    }
    // 完整详情就绪后应用并完成首行准备（背景图只给缓存命中留一点时间，见 `MediaPreloadTask.loadDetail`）。
    .onChange(of: preloadTask.isDetailReady) { _, isLoaded in
      if isLoaded, pageRequestsAllowed, presentationStyle == .standard {
        Task { @MainActor in
          hasRefreshedSubscriptionAfterFullDetail = await Self.applyReadyPreloadedDetail(
            from: preloadTask,
            to: viewModel,
            hasRefreshedSubscription: hasRefreshedSubscriptionAfterFullDetail
          )
        }
      }
    }
    .onChange(of: preloadTask.fullDetail) { _, detail in
      guard pageRequestsAllowed, presentationStyle == .direct, let detail else { return }
      viewModel.applyFullDetail(detail)
      isContentReady = true
      guard !hasRefreshedSubscriptionAfterFullDetail else { return }
      Task { @MainActor in
        hasRefreshedSubscriptionAfterFullDetail = await viewModel.refreshSubscriptionStatus()
      }
    }
    // 首行就绪后只揭示一次，随后权限变化不让页面退回加载态。
    .onChange(of: viewModel.isFirstRowReady) { _, ready in
      if ready {
        isContentReady = true
      }
    }
    // 应用完整详情时分季可能尚未就绪，加载完成后补查订阅状态。
    .onChange(of: preloadTask.isSeasonDataLoaded) { _, isLoaded in
      if pageRequestsAllowed && isLoaded && canSubscribeMedia && !hasRefreshedSubscriptionAfterFullDetail
        && viewModel.detail.type == "电视剧"
      {
        Task { @MainActor in
          let didRefresh = await viewModel.refreshSubscriptionStatus()
          hasRefreshedSubscriptionAfterFullDetail =
            didRefresh || hasRefreshedSubscriptionAfterFullDetail
        }
      }
    }
    .modifier(TrailerPresentation(
      api: apiService, request: trailerRequest, plan: $loadedTrailer, presented: $presentedTrailer,
      onResult: handleTrailerResult))
    .sheet(item: $sheetSubscribe) { subscribe in
      SubscribeSheet(apiService: apiService, subscribe: subscribe, isNewSubscription: true) {
        // 订阅完成后刷新订阅状态（通过 ViewModel 代理到 preloadTask）
        Task {
          await viewModel.refreshSubscriptionStatus()
        }
      }
    }
    .alert(
      SubscriptionCancelConfirmation.title,
      isPresented: $showUnsubscribeConfirm,
      presenting: unsubscribeConfirmation
    ) { confirmation in
      Button("取消", role: .cancel) { unsubscribeConfirmation = nil }
      Button(SubscriptionCancelConfirmation.confirmButtonTitle, role: .destructive) {
        unsubscribeConfirmation = nil
        Task {
          guard await viewModel.cancelSubscription(confirmation: confirmation) else {
            notificationManager.show(
              message: viewModel.unsubscribeFailureMessage
                ?? SubscriptionCancelConfirmation.failureMessage,
              type: .error
            )
            return
          }
        }
      }
    } message: { confirmation in
      Text(confirmation.message)
    }
    .onReceive(apiService.navigationResets) { _ in
      cancelHeaderSubscriptionActions()
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: apiService)
      sheetSubscribe = nil
      showUnsubscribeConfirm = false
      unsubscribeConfirmation = nil
      selectedDoubanDiscussion = nil
      afterPlaybackOptions = nil
      showsPlaybackOptions = false
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    // 短评/影评详情：正文长文靠段落焦点停靠点驱动纵向滚动，不用浏览器打开豆瓣链接。
    .sheet(item: $selectedDoubanDiscussion) { entry in
      DoubanDiscussionDetailSheet(
        entry: entry,
        avatarURL: apiService.getDoubanCommentAvatarImageUrl(entry.avatar)
      )
    }
    .onReceive(apiService.sessionScope.playbackCoordinator.discSearch.changes) {
      let handingOff = focusedAuxiliaryHeader == .discSearch && !showsHeaderPlay
      viewModel.refreshMovieDiscs()
      if handingOff, showsHeaderPlay, navigationCoordinator.topEntryID == routeID {
        focusedButton = .play
      }
    }
    .onChange(of: viewModel.inAppPlaybackTarget) { old, _ in
      guard old != nil else { return }
      afterPlaybackOptions = nil
      showsPlaybackOptions = false
    }
    .sheet(isPresented: $showsPlaybackOptions, onDismiss: runAfterPlaybackOptions) {
      MoviePlaybackSheet(
        movie: viewModel.detail, resumes: viewModel.movieWatchState?.resumes == true,
        header: viewModel.moviePlayDecision?.target.movieFile,
        loadFiles: { await viewModel.movieFileOptions(onUpdate: $0) },
        setPreferred: viewModel.movieFilePreferenceWriter,
        watchMarks: apiService.sessionScope.watchMarks,
        searchDisc: movieSearch(for:),
        onPlay: { choice in
          let snapshot = apiService.sessionSnapshot()
          let target = viewModel.inAppPlaybackTarget
          afterPlaybackOptions = {
            guard target != nil, viewModel.inAppPlaybackTarget == target, apiService.isSessionUnchanged(from: snapshot) else { return }
            playbackFocusHandoff.play(
              returningTo: .detailHeader(routeID: routeID), on: apiService.sessionScope.playbackCoordinator
            ) {
              viewModel.playMovie(choice)
            }
          }
          showsPlaybackOptions = false
        }
      )
    }
    // 播放结束或取消后回到头部「播放」，详情页已不在栈顶就不写焦点。
    .playbackFocusReturn(
      $playButtonRestore, focused: focusedButton, focus: $focusedButton, isEnabled: allowsRequests,
      canRestore: { _ in
        navigationCoordinator.topEntryID == routeID && !isEntryLoading && viewModel.displayedPlaybackTarget != nil
      },
      match: {
        return $0 == .detailHeader(routeID: routeID) ? .play : nil
      }
    )
    // 设置为晚到（例如启动后才拿到 BACKEND_VERSION）或详情后到时补发首屏请求；
    // 请求成功后 `loadDoubanDiscussionIfNeeded` 自己不会再重发。
    .onChange(of: canLoadDoubanDiscussion) { _, canLoad in
      guard canLoad, pageRequestsAllowed else { return }
      viewModel.loadDoubanDiscussionIfNeeded()
    }
    // 普通推入时先请求一次，转场中没接住才补写。直达时只在转场完成后交接。
    .background(InitialFocusAction(
      isEnabled: (presentationStyle == .direct ? !hasAppeared : allowsRequests && !didReceiveInitialFocus)
        && scenePhase == .active
        && navigationCoordinator.isStackInteractive && navigationCoordinator.topEntryID == routeID,
      contentFocusMatches: isHeroFocused || isContentFocused,
      onContentFocus: {
        hasAppeared = true
        didReceiveInitialFocus = true
      },
      action: {
        guard focusedAuxiliaryHeader == nil, !isContentFocused else { return }
        focusedButton = preferredHeaderFocus
      }
    ))
  }

  private func runAfterPlaybackOptions() {
    let action = afterPlaybackOptions
    afterPlaybackOptions = nil
    action?()
  }

  private func navigateFromSecondPage(to destination: Person) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: ResourceSearchRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: SubtitleSearchRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: SubscribeSeasonRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateToMediaFromSecondPage(_ media: MediaInfo) {
    let sourceToken = navigationCoordinator.sourceToken()
    Task { @MainActor in
      await mediaActionHandler.openMediaDetail(
        media,
        in: navigationCoordinator,
        sourceToken: sourceToken,
        loadingPosterURL: media.imageURLs(using: apiService).poster
      )
    }
  }

  /// 目标交接会重建详情子树，旧来源页不会走 Pop，需要主动取消页面级任务。
  /// 判定必须用“本页面实例创建时的媒体 id”而不是 `viewModel.detail.id`：
  /// 目标页应用完整详情后 `detail.id` 会从 partial 变成 full，不能拿它和 partial 目标比较，
  /// 否则新页面会在后续 onAppear/onDisappear（打开子页、切 Tab 返回）被误判成旧页并清空状态。
  nonisolated static func shouldCancelReplacedSourcePage(
    hasReplacedTarget: Bool,
    effectiveTargetID: MediaInfo.ID?,
    pageMediaID: MediaInfo.ID
  ) -> Bool {
    hasReplacedTarget && effectiveTargetID != pageMediaID
  }

  private func handleRouteRemovalIfNeeded() {
    if imageLifecycle.isRemoved {
      guard !didReleaseAfterPop else { return }
      didReleaseAfterPop = true
      viewModel.cancelForPop()
      return
    }
    // 目标交接替换整棵详情子树时不会走 Pop；只有被替换的来源页实例需要清理。
    if Self.shouldCancelReplacedSourcePage(
      hasReplacedTarget: navigationCoordinator.hasReplacedDetailTarget(entryID: routeID),
      effectiveTargetID: navigationCoordinator.detailTarget(forEntryID: routeID)?.id,
      pageMediaID: pageMediaID
    ) {
      viewModel.cancelForPop()
    }
  }

  // MARK: - 订阅 UI 操作（业务逻辑委托给 ViewModel）

  /// 详情最终失败时结束占位；确认 TMDB 目标期间的来源页失败不能算到目标页头上。
  static func shouldEndPlaceholdersOnDetailFailure(
    isDetailFailed: Bool, isAwaitingDetailTarget: Bool
  ) -> Bool {
    isDetailFailed && !isAwaitingDetailTarget
  }

  @MainActor
  @discardableResult
  static func applyReadyPreloadedDetail(
    from preloadTask: MediaPreloadTask,
    to viewModel: MediaDetailViewModel,
    hasRefreshedSubscription: Bool,
    requiresBackgroundReady: Bool = true
  ) async -> Bool {
    guard !requiresBackgroundReady || preloadTask.isDetailReady,
      let fullDetail = preloadTask.fullDetail
    else {
      return hasRefreshedSubscription
    }

    viewModel.applyFullDetail(fullDetail)

    guard !hasRefreshedSubscription else {
      return true
    }

    return await viewModel.refreshSubscriptionStatus()
  }

  static let activeSubscriptionRefreshIntervalNanoseconds: UInt64 = 60 * 1_000_000_000

  @MainActor
  static func runActiveSubscriptionRefreshLoop(
    refreshIfNeeded: () async -> Void,
    sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
    isCancelled: () -> Bool = { Task.isCancelled }
  ) async {
    while !isCancelled() {
      await sleep(activeSubscriptionRefreshIntervalNanoseconds)
      guard !isCancelled() else { break }
      await SessionOperation.$isBackground.withValue(true) {
        await refreshIfNeeded()
      }
    }
  }

  @MainActor
  static func shouldRefreshActiveSubscriptionStatus(
    preloadTask: MediaPreloadTask,
    viewModel: MediaDetailViewModel
  ) -> Bool {
    if viewModel.isSubscribed {
      return true
    }
    if let seasonViewModel = preloadTask.seasonViewModel,
      !seasonViewModel.subscribedSeasons.isEmpty
    {
      return true
    }
    return false
  }

  @MainActor
  static func refreshActiveSubscriptionStatusOnSceneActivation(
    scenePhase: ScenePhase,
    refreshUnsubscribedMovie: () -> Void = {},
    shouldRefresh: () -> Bool,
    refresh: () async -> Void
  ) async {
    guard scenePhase == .active else { return }
    if shouldRefresh() {
      await refresh()
    } else {
      refreshUnsubscribedMovie()
    }
  }

  /// 能直接订阅的条目按下订阅时先不动：正在取消订阅，或按钮还在转圈，等订阅状态和电影入库的结论。
  /// 订阅状态没定就照常执行，来源编号查到未订阅、实际已按 TMDB 编号订阅过的条目会打开新建表单。
  /// 入库没定就照常执行，已入库的电影会按普通订阅新建。
  static func blocksHeaderSubscribe(
    detail: MediaInfo, isUnsubscribing: Bool, preloadTask: MediaPreloadTask, awaitsMovieLibrary: Bool = false
  ) -> Bool {
    guard detail.canDirectlySubscribe else { return false }
    return isUnsubscribing || preloadTask.isDirectSubscriptionStatusPending || awaitsMovieLibrary
  }

  static func performHeaderSubscribeAction(
    isSubscribed: Bool,
    showUnsubscribeConfirm: () -> Void,
    startSubscribe: () -> Void
  ) {
    if isSubscribed {
      showUnsubscribeConfirm()
    } else {
      startSubscribe()
    }
  }

  static func performHeaderSubscribeAction(
    isSubscribed: Bool,
    refreshSubscribedState: () async -> Bool?,
    showUnsubscribeConfirm: () async -> Void,
    startSubscribe: () -> Void
  ) async {
    guard await refreshSubscribedState() == isSubscribed, !Task.isCancelled else { return }
    if isSubscribed {
      await showUnsubscribeConfirm()
    } else {
      startSubscribe()
    }
  }

  // Xcode 27.2 的 Release 优化器内联此判断时可能触发 SIL 校验崩溃。
  @inline(never)
  /// 使用季订阅模型的剧。简化时仍由同一模型提供订阅状态、试看和确认框。
  static func shouldShowSeasonSubscriptionSection(canSubscribeMedia: Bool, detail: MediaInfo) -> Bool {
    canSubscribeMedia && detail.type == "电视剧" && !detail.canDirectlySubscribe
  }

  nonisolated static func shouldShowOtherInfo(
    canSubscribeMedia: Bool,
    canSearchResources: Bool
  ) -> Bool {
    !canSubscribeMedia && !canSearchResources
  }

  static func isSeasonInformationUnavailable(
    canSubscribeMedia: Bool,
    detail: MediaInfo,
    isSeasonDataLoaded: Bool,
    seasonCount: Int?,
    hasSeasonLoadError: Bool,
    isSeasonLoading: Bool = false
  ) -> Bool {
    canSubscribeMedia && detail.type == "电视剧" && !detail.canDirectlySubscribe
      && isSeasonDataLoaded && (seasonCount ?? 0) == 0 && !hasSeasonLoadError && !isSeasonLoading
  }

  static func headerSubscribeButtonTitle(
    isSubscribed: Bool, detail: MediaInfo, seasonPresentation: DetailSeasonPresentation = .shelf,
    upgrades: Bool = false
  ) -> String {
    if detail.canDirectlySubscribe || seasonPresentation.singleSeason != nil {
      return isSubscribed ? "已订阅" : upgrades ? "洗版" : "订阅"
    }
    return "分季订阅"
  }

  /// 头部订阅按钮是否显示加载图标。
  ///
  /// 分季按钮在等 TMDB 目标（默认详情入口）期间也算加载：来源页的共享预载可能已经把来源分季拉回来，
  /// 目标页随后还会重新加载目标分季。不能在这中间停转再转，否则就是「加载完又加载」两次变化。
  /// 直订条目在页面就绪、订阅状态和电影入库都有结论前转圈，停转时一次写对。
  nonisolated static func headerSubscribeShowsLoadingIcon(
    isDirect: Bool,
    isEntryLoading: Bool,
    isAwaitingDetailTarget: Bool,
    isDirectSubscriptionStatusPending: Bool,
    isSeasonLoading: Bool,
    isSeasonDataLoaded: Bool,
    hasSeasonLoadError: Bool,
    isDetailFailed: Bool
  ) -> Bool {
    // 等 TMDB 目标期间，来源详情的失败不代表目标会失败：按钮保持转圈；
    // 目标落定后再按当前详情的失败状态决定是否停转。
    if isAwaitingDetailTarget { return true }
    guard !isDetailFailed else { return false }
    if isDirect {
      return isEntryLoading || isDirectSubscriptionStatusPending
    }
    let seasonWaiting =
      isSeasonLoading
      || (!isSeasonDataLoaded && !hasSeasonLoadError && !isDetailFailed)
    return seasonWaiting
  }

  /// 预载目标能直接复用时返回它：后端映射的目标，或条目本身没有编号时的名称目标。
  nonisolated static func heroPreloadedJumpTarget(
    preloadedTarget: MediaInfo?, isBackendConfirmed: Bool, targetMedia: MediaInfo
  ) -> MediaInfo? {
    guard let preloadedTarget,
      MediaActionHandler.canReusePreloadedTarget(
        isBackendConfirmed: isBackendConfirmed, confirmedMedia: targetMedia)
    else { return nil }
    return preloadedTarget
  }

  /// Hero「TMDB」按哪份条目出发：完整详情有编号用完整详情；没有时卡片有编号才用卡片；
  /// 两边都没有则仍用完整详情（按完整详情的片名识别）。
  nonisolated static func heroTMDBTargetMedia(detail: MediaInfo, card: MediaInfo) -> MediaInfo {
    if MediaIdentifier.validNumericIdentifier(detail.tmdb_id) != nil { return detail }
    if MediaIdentifier.validNumericIdentifier(card.tmdb_id) != nil { return card }
    return detail
  }

  struct HeroPlayLabel: Equatable {
    let title: String
    var progress: Double? = nil
    let accessibilityLabel: String
  }

  /// 首帧按普通「播放」留宽。图标从胶囊中心移到左端，进度和文字从右侧滑入。
  struct HeroPlayButtonLabel: View {
    let label: HeroPlayLabel?
    var checkingLibrary = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      let waiting = label == nil
      HStack(spacing: 14) {
        Image(systemName: AppSymbol.play).hidden()
        HStack(spacing: 14) {
          if let progress = label?.progress {
            PlaybackProgressBar(fraction: progress)
              .transition(.opacity)
          }
          Text(label?.title ?? "播放")
            .monospacedDigit()
            .contentTransition(.opacity)
        }
        .opacity(waiting ? 0 : 1)
        .offset(x: waiting && !reduceMotion ? 26 : 0)
      }
      .overlay {
        GeometryReader { row in
          let width = row.size.width
          LoadingIcon(systemImage: AppSymbol.play, isLoading: checkingLibrary)
            .visualEffect { icon, geometry in
              icon.offset(x: waiting ? (width - geometry.size.width) / 2 : 0)
            }
            .frame(maxHeight: .infinity)
        }
      }
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: label)
    }
  }

  struct HeroButtonsAnimationKey: Equatable {
    let showsPlay: Bool
    let showsTrailer: Bool
    let playLabel: HeroPlayLabel?
    let showsFavorite: Bool
    let showsLibraryApp: Bool
    let showsDouban: Bool
    let showsSource: Bool
    let subscriptionTitle: String
    let showsReplacedSourceButtons: Bool
  }

  /// 头部「播放」按钮的文字和进度条；进度第一次读完前为 nil，按钮只有播放图标。
  static func heroPlayLabel(
    isReady: Bool, seriesAction: SeriesPlayAction?, movieProgress: Double?, resumesMovie: Bool = false
  ) -> HeroPlayLabel? {
    guard isReady else { return nil }
    if let seriesAction {
      return HeroPlayLabel(
        title: seriesAction.title, progress: seriesAction.progress, accessibilityLabel: seriesAction.accessibilityLabel)
    }
    if resumesMovie || movieProgress != nil {
      return HeroPlayLabel(title: "继续播放", progress: movieProgress, accessibilityLabel: "继续播放")
    }
    return HeroPlayLabel(title: "播放", accessibilityLabel: "播放")
  }

  private func handleTrailerResult(_ plan: TrailerPlan, _ result: TrailerPlan.Result) {
    guard navigationCoordinator.topEntryID == routeID, scenePhase == .active, plan.canPlay(using: apiService) else { return }
    switch result {
    case .youtube(let url, let inAppFailed):
      let reason: String
      if inAppFailed {
        reason = "YouTube 预告片未能在应用内起播，也无法打开 YouTube App"
      } else {
        switch plan.source {
        case .local: reason = "本地预告片无法起播，也无法打开 YouTube App"
        case .youtube: reason = "无法打开 YouTube App"
        }
      }
      openURL(url) { accepted in
        if !accepted && apiService.isSessionUnchanged(from: plan.snapshot) {
          Logger.warning("[Trailer] \(reason)")
          notificationManager.show(message: "\(reason)。请确认已安装 YouTube App。", type: .error)
        }
      }
    case .interrupted:
      notificationManager.show(message: "\(plan.title)播放中断，请重试。", type: .error)
    case .unavailable:
      notificationManager.show(message: "\(plan.title)暂时无法播放，请稍后重试。", type: .error)
    case .finished, .cancelled: break
    }
  }

  /// 首位查询期间只有一个可聚焦的加载按钮。结果出来时原位换标签，避免删除焦点再创建按钮。
  private func heroActionRow<Other: View>(@ViewBuilder other: () -> Other) -> some View {
    let loadingButtonBecameSubscription = presentationStyle == .standard && viewModel.cardButtonState == .fallback
    return HStack(spacing: 20) {
      if loadingButtonBecameSubscription && showsHeaderPlay {
        heroActionButton(play: true)
        playbackOptionsButton
      }
      if loadingButtonBecameSubscription ? canSubscribeMedia : showsHeaderPlay {
        heroActionButton(play: !loadingButtonBecameSubscription)
      }
      if !settlingHeroButtons {
        if !loadingButtonBecameSubscription {
          if showsHeaderPlay { playbackOptionsButton }
          if canSubscribeMedia { heroActionButton(play: false) }
        }
        favoriteButton
        if let target = viewModel.watchMarkTarget {
          WatchMarkButton(marks: apiService.sessionScope.watchMarks, target: target, compact: true,
            disabled: !pageRequestsAllowed || isEntryLoading)
            .focused($focusedAuxiliaryHeader, equals: .watchMark)
            .transition(.opacity)
        }
        if let trailerPlan {
          Button {
            guard presentedTrailer == nil, scenePhase == .active, trailerPlan.canPlay(using: apiService) else { return }
            if let url = trailerPlan.externalOnlyURL {
              handleTrailerResult(trailerPlan, .youtube(url))
            } else {
              presentedTrailer = trailerPlan
            }
          } label: {
            Label(trailerPlan.title, systemImage: AppSymbol.trailer).foregroundStyle(.primary)
          }
          .accessibilityHint(trailerPlan.accessibilityHint)
          .focused($focusedAuxiliaryHeader, equals: .trailer)
          .transition(.opacity)
        }
        if !showsHeaderPlay, let movieSearch {
          DiscSearchButton(search: movieSearch, compact: true)
            .focused($focusedAuxiliaryHeader, equals: .discSearch)
        }
        other()
      }
    }
    // 按钮行一直都在，收藏状态还没读到、按钮没显示时也由它读取。
    .task(id: pageRequestsAllowed && scenePhase == .active ? viewModel.watchMarkOwnerRequest?.requestID : nil) {
      guard pageRequestsAllowed, scenePhase == .active else { return }
      await viewModel.prepareWatchMarkOwner()
    }
    .task(id: favoriteRequest?.requestID) {
      guard let target = favoriteRequest else { return }
      await apiService.sessionScope.favorites.refresh(target)
    }
  }

  /// 收藏按钮的内容；不能收藏，或入库查询得到的条目还没读到状态时为 nil。
  private var heroFavorite: (itemID: FavoriteTarget, presentation: MediaFavorites.Presentation)? {
    guard let itemID = viewModel.favoriteTarget else { return nil }
    let favorites = apiService.sessionScope.favorites
    guard viewModel.showsFavoriteWhileLoading || favorites.status(of: itemID) != .unknown,
      let presentation = favorites.presentation(of: itemID) else { return nil }
    return (itemID, presentation)
  }

  private var favoriteRequest: FavoriteTarget? {
    pageRequestsAllowed && scenePhase == .active ? viewModel.favoriteTarget : nil
  }

  @ViewBuilder
  private var favoriteButton: some View {
    if let (itemID, presentation) = heroFavorite {
      Button {
        guard allowsRequests, !isEntryLoading else { return }
        let favorites = apiService.sessionScope.favorites
        Task {
          guard let problem = await favorites.perform(presentation, on: itemID) else { return }
          notificationManager.show(message: problem, type: .error)
        }
      } label: {
        LoadingIcon(systemImage: presentation.systemImage, isLoading: presentation.isLoading)
          .foregroundStyle(.primary)
          .opacity(isEntryLoading ? 0.35 : 1)
      }
      .buttonBorderShape(.circle)
      .focused($focusedAuxiliaryHeader, equals: .favorite)
      .transition(.opacity)
      .accessibilityLabel(presentation.title)
      .accessibilityValue(isEntryStillLoading || presentation.isLoading ? "加载中" : "")
    }
  }

  private var movieSearch: DiscSearch? { movieSearch(for: nil) }

  private func movieSearch(for file: MovieFile?) -> DiscSearch? {
    guard allowsRequests, !isEntryLoading, viewModel.detail.type == "电影" else { return nil }
    let header = viewModel.movieServerTarget
    let serverItem = file.map { PlaybackTarget.movieFile($0.target(expected: LibraryItemExpectation(media: viewModel.detail)),
      fallback: nil) } ?? header
    return DiscSearch(apiService, media: viewModel.detail, available: viewModel.movieDisc, hasServerItem: serverItem != nil) { inventory in
      let snapshot = apiService.sessionSnapshot()
      let play = {
        guard apiService.isSessionUnchanged(from: snapshot) else { return }
        let coordinator = apiService.sessionScope.playbackCoordinator
        let target: PlaybackTarget
        if let inventory, let local = inventory.target(),
          viewModel.movieDisc == inventory || coordinator.cachedDiscs(for: viewModel.detail) == inventory {
          target = serverItem ?? local
        } else if inventory == nil, let serverItem {
          target = serverItem
        } else {
          coordinator.inform("原盘已变化，请重新进入详情页")
          return
        }
        guard file != nil || header == viewModel.movieServerTarget else {
          coordinator.inform("播放文件已变化，请重新选择")
          return
        }
        playbackFocusHandoff.play(returningTo: .detailHeader(routeID: routeID), on: coordinator) {
          if serverItem != nil { coordinator.findDisc(for: target, media: viewModel.detail, inventory: inventory) }
          else { coordinator.play(target, media: viewModel.detail) }
        }
      }
      if showsPlaybackOptions {
        afterPlaybackOptions = play
        showsPlaybackOptions = false
      } else { play() }
    }
  }

  @ViewBuilder
  private var playbackOptionsButton: some View {
    let playbackTarget = viewModel.inAppPlaybackTarget
    // 剧在集列表里逐集选。
    if viewModel.detail.type == "电影", playbackTarget == nil, viewModel.movieDisc != nil {
      if let movieSearch { DiscSearchButton(search: movieSearch, compact: true) }
    } else if viewModel.detail.type == "电影" {
      Button {
        guard allowsRequests, !isEntryLoading, playbackTarget != nil else { return }
        viewModel.freezeHeaderSelection()
        showsPlaybackOptions = true
      } label: {
        Image(systemName: AppSymbol.playbackOptions)
          .foregroundStyle(.primary)
          .opacity(isEntryLoading ? 0.35 : 1)
      }
      .buttonBorderShape(.circle)
      .disabled(playbackTarget == nil || isEntryLoading || !allowsRequests)
      .focused($focusedAuxiliaryHeader, equals: .playbackOptions)
      .transition(.opacity)
      .accessibilityLabel("播放选项")
      .accessibilityValue(isEntryStillLoading || playbackTarget == nil ? "加载中" : "")
    }
  }

  private func heroActionButton(play: Bool) -> some View {
    let playbackTarget = viewModel.displayedPlaybackTarget
    let playLabel = settlingHeroButtons ? nil : heroPlayLabel
    let label = subscriptionLabel
    let playTitle = settlingHeroButtons ? "正在查询入库状态" : playLabel?.accessibilityLabel ?? "播放"
    let loading = play ? !allowsRequests || playbackTarget == nil || playLabel == nil : label.loading
    let value = play ? "" : label.value
    let subscribe = play ? nil : headerSubscriptionAction(label: label)
    return Button {
      if play {
        guard !settlingHeroButtons else { return }
        guard allowsRequests, !isEntryLoading, let playbackTarget else {
          notificationManager.show(message: "正在准备播放，请稍候", duration: 1.5)
          return
        }
        playbackFocusHandoff.play(
          returningTo: .detailHeader(routeID: routeID),
          on: apiService.sessionScope.playbackCoordinator
        ) {
          viewModel.playFromHeader(playbackTarget)
        }
      } else {
        subscribe?()
      }
    } label: {
      HStack(spacing: 0) {
        if play {
          HeroPlayButtonLabel(label: playLabel, checkingLibrary: settlingHeroButtons)
        } else {
          Label {
            Text(label.title).contentTransition(.opacity)
          } icon: {
            LoadingIcon(systemImage: label.icon, isLoading: label.loading)
          }
        }
      }
      .foregroundStyle(.primary)
      .opacity(isEntryLoading ? 0.35 : 1)
    }
    .focused($focusedButton, equals: play ? .play : .subscribe)
    .transition(.opacity)
    .accessibilityLabel(play ? playTitle : label.title)
    .accessibilityValue(isEntryStillLoading || loading ? "加载中" : value)
  }

  /// 容器只观察焦点，按下时需要把焦点交给实际展示的卡片。
  private func enterContentPage() {
    guard contentEntry == .ready else { return }
    let row = firstVisibleRow
    switch row {
    case "credits":
      if creditKind == .crew {
        focusedDirectorId = DetailContentLayout.entryID(
          in: viewModel.uniqueDirectors, anchor: directorImageAnchorId)
      } else {
        focusedActorId = DetailContentLayout.entryID(
          in: viewModel.actorsPaginator.items, anchor: actorImageAnchorId)
      }
    case "doubanDiscussion":
      let entries = viewModel.doubanPaginator(for: viewModel.doubanDiscussionKind).items
      focusedDiscussionId = DetailContentLayout.entryID(in: entries, anchor: discussionAnchorId)
        ?? Self.doubanStatusFocusID
    case "":
      notificationManager.show(message: "暂无其他信息", duration: 1.5)
    default:
      contentFocusRequest = (row, UUID())
    }
  }

  private func headerSubscriptionAction(label: SubscriptionLabel) -> () -> Void {
    let detail = viewModel.detail
    let presentation = seasonPresentation
    let season = presentation.singleSeason
    let seasons = preloadTask.seasonViewModel
    let subscribed = isSubscribed
    let seasonIntent = seasons?.hasSubscriptionSnapshot == true ? subscribed : nil
    return {
      guard allowsRequests, !isEntryLoading, !isAwaitingDetailTarget, !preloadTask.isDetailFailed else { return }
      if let season, let seasons {
        guard let number = season.subscriptionSeason else { return }
        if seasons.isSeasonCancellingTrial(number) {
          seasons.episodeTrialNoticeSeason = number
          return
        }
        guard !label.loading else { return }
        let source = navigationCoordinator.sourceToken()
        if let action = seasons.startSeasonAction(
          season: season, isSubscribed: seasonIntent,
          isCurrent: {
            navigationCoordinator.isCurrent(source) && preloadTask.seasonViewModel === seasons
              && focusedButton == .subscribe && seasonPresentation.singleSeason == season
          }
        ) {
          singleSeasonAction = action
        }
      } else if !detail.canDirectlySubscribe {
        // 组目录慢时仍可主动选季，不能在查询返回后把这次按下改成订阅。
        guard detail.type == "电视剧", contentEntry == .ready else { return }
        // 在交接前固定分季行，焦点离开按钮和季卡接住焦点的回调顺序不固定。
        keepsSeasonShelf = true
        requestsSeasonFocus = true
      } else {
        guard !Self.blocksHeaderSubscribe(
          detail: detail, isUnsubscribing: viewModel.isUnsubscribing, preloadTask: preloadTask,
          awaitsMovieLibrary: awaitsMovieLibrary)
        else { return }
        handleHeaderSubscribe(isSubscribed: subscribed)
      }
    }
  }

  /// 打开表单就会创建订阅。查重期间到达的入库结果只能影响下一次按下。
  @discardableResult
  static func startHeaderSubscribeAction(
    viewModel: MediaDetailViewModel, isSubscribed: Bool,
    isCurrent: @escaping @MainActor () -> Bool,
    showUnsubscribeConfirm: @escaping @MainActor () async -> Void,
    startSubscribe: @escaping @MainActor (Subscribe) -> Void
  ) -> Task<Void, Never>? {
    let request = isSubscribed ? nil : viewModel.buildSubscribeRequest()
    return viewModel.startHeaderSubscription {
      guard isCurrent() else { return }
      await Self.performHeaderSubscribeAction(
        isSubscribed: isSubscribed,
        refreshSubscribedState: {
          let didRefresh = await viewModel.refreshSubscriptionStatus()
          guard didRefresh, isCurrent() else { return nil }
          return viewModel.isSubscribed
        },
        showUnsubscribeConfirm: showUnsubscribeConfirm,
        startSubscribe: { if let request { startSubscribe(request) } }
      )
    }
  }

  private func cancelHeaderSubscriptionActions() {
    singleSeasonAction?.cancel()
    singleSeasonAction = nil
    viewModel.cancelHeaderSubscription()
  }

  private func handleHeaderSubscribe(isSubscribed: Bool) {
    let source = navigationCoordinator.sourceToken()
    let isCurrent = { @MainActor in
      !Task.isCancelled && navigationCoordinator.isCurrent(source) && focusedButton == .subscribe
        && sheetSubscribe == nil && !showUnsubscribeConfirm && !showsPlaybackOptions && selectedDoubanDiscussion == nil
    }
    guard isCurrent() else { return }
    Self.startHeaderSubscribeAction(
      viewModel: viewModel, isSubscribed: isSubscribed,
      isCurrent: isCurrent,
      showUnsubscribeConfirm: {
        do {
          let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
          guard isCurrent(), viewModel.isSubscribed else { return }
          if let confirmation {
            unsubscribeConfirmation = confirmation
            showUnsubscribeConfirm = true
          } else {
            notificationManager.show(
              message: SubscriptionCancelConfirmation.unresolvedMessage(
                for: viewModel.detail, access: apiService.accessPolicy),
              type: .error
            )
          }
        } catch is CancellationError {
          return
        } catch {
          guard isCurrent() else { return }
          notificationManager.show(message: SubscriptionCancelConfirmation.failureMessage, type: .error)
        }
      },
      startSubscribe: { sheetSubscribe = $0 }
    )
  }

  private static let entryCaptionLineHeight = UIFont.preferredFont(forTextStyle: .caption1).lineHeight

  /// 入口加载期的就地占位行：与真实 caption 文本等高，细而淡。
  private func placeholderLine(width: CGFloat) -> some View {
    Text("\u{00A0}")
      .font(.caption)
      .frame(width: width)
      .overlay {
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.white.opacity(0.18))
          .frame(height: Self.entryCaptionLineHeight * 0.4)
      }
      .accessibilityHidden(true)
  }

  /// 多行 caption 文本相比「单行 × 行数」多出的行距：占位两行需补 2pt 才等于真实两行文本高度，
  /// 否则两行简介就绪后标题会被顶起约 2pt。
  private static let entryCaptionInterlineSpacing: CGFloat = 2

  @ViewBuilder
  private func heroSection(scrollProxy: ScrollViewProxy) -> some View {
    let detail = viewModel.detail
    ZStack(alignment: .bottom) {
      // Content
      HStack(alignment: .bottom, spacing: 0) {
        // Left Side: Title, Metadata, Overview, Buttons
        VStack(alignment: .leading, spacing: 20) {
          // Title
          Text(detail.cleanedTitle ?? "Unknown")
            .font(.title2.bold())
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 740, alignment: .leading)

          // 第一行元数据组装见 `MediaMetadataText.primaryLine`：
          // 空串/畸形类型不再拼出悬空分隔符（F-038/F-043/F-046）。
          let metadataTexts1: [String] = MediaMetadataText.primaryLine(for: detail)

          if isEntryLoading {
            placeholderLine(width: 320)
              .modifier(PlaceholderShimmer(isActive: !preloadTask.isDetailFailed))
              .transition(.opacity)
          } else if !metadataTexts1.isEmpty {
            Text(metadataTexts1.joined(separator: " · "))
              .font(.caption)
              .lineLimit(2)
              .foregroundColor(.primary)
              .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
              .frame(maxWidth: 740, alignment: .leading)
              .transition(.opacity)
          }

          // Overview
          if isEntryLoading {
            VStack(alignment: .leading, spacing: Self.entryCaptionInterlineSpacing) {
              placeholderLine(width: 720)
              placeholderLine(width: 640)
            }
            .modifier(PlaceholderShimmer(isActive: !preloadTask.isDetailFailed))
            .transition(.opacity)
          } else if let overview = detail.overview, !overview.isEmpty {
            let cleanedOverview =
              overview
              .components(separatedBy: .newlines)
              .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
              .filter { !$0.isEmpty }
              .joined(separator: " ")
            Text(cleanedOverview)
              .font(.caption)
              .lineLimit(5)
              .frame(maxWidth: 740, alignment: .leading)
              .foregroundColor(.secondary)
              .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
              .transition(.opacity)
          }

          // Detailed metadata line
          // 第二行元数据组装见 `MediaMetadataText.secondaryLine`（同上）。
          // 来源排在最前；这一行加载完才显示，默认 TMDB 详情确认目标期间不会先露出来源页的名字。
          let metadataTexts2: [String] = MediaMetadataText.secondaryLine(
            for: detail, fallbackSource: viewModel.routeSource)

          if isEntryLoading {
            placeholderLine(width: 420)
              .modifier(PlaceholderShimmer(isActive: !preloadTask.isDetailFailed))
              .transition(.opacity)
          } else if !metadataTexts2.isEmpty {
            Text(metadataTexts2.joined(separator: " · "))
              .font(.caption)
              .lineLimit(2)
              .foregroundColor(.primary)
              .frame(maxWidth: 740, alignment: .leading)
              .transition(.opacity)
          }

          // Action Buttons — Apple TV style: primary + icon buttons
          if presentationStyle == .direct && !allowsRequests {
            Label("正在验证登录状态…", systemImage: AppSymbol.account)
              .font(.caption).foregroundStyle(.secondary)
          }
          heroActionRow {
            // TMDB Jump Button：完整详情有编号用完整详情，没有时卡片有编号才用卡片，
            // 两边都没有则按完整详情的片名识别；选季通过 mappingMedia 借卡片的季。
            if canJumpToTMDB {
              let targetMedia = Self.heroTMDBTargetMedia(
                detail: viewModel.detail, card: preloadTask.partialMedia)
              let preloadedTarget = preloadTask.tmdbTarget
              let targetTmdbId =
                MediaIdentifier.validNumericIdentifier(preloadedTarget?.tmdb_id)
                ?? MediaIdentifier.validNumericIdentifier(preloadTask.tmdbId)
                ?? MediaIdentifier.validNumericIdentifier(targetMedia.tmdb_id)
              let isButtonLoading =
                targetTmdbId == nil
                && (!preloadTask.isTmdbRecognitionFinished || preloadTask.isOpenedDetailTMDBPending)

              Button(action: {
                guard allowsRequests, !isEntryLoading, tmdbJumpTask == nil else { return }
                let navigationSource = navigationCoordinator.sourceToken()
                let actionSource = MediaActionSource(
                  coordinator: navigationCoordinator, token: navigationSource)
                let waitsForIdentification = isButtonLoading
                // 只有确实在等预载识别时才提前开启识别进度；已有预载目标或 TMDB 编号时不触发进度抖动。
                let attempt = waitsForIdentification
                  ? mediaActionHandler.beginRecognition(source: actionSource)
                  : nil
                tmdbJumpTask = Task {
                  defer {
                    tmdbJumpTask = nil
                    if let attempt { mediaActionHandler.endRecognition(attempt) }
                  }
                  // 识别还没结束时等它的结果，不另起一次；按钮一直在转圈。
                  if waitsForIdentification { await preloadTask.waitForTMDBIdentification() }
                  guard !Task.isCancelled else { return }
                  let targetMedia = Self.heroTMDBTargetMedia(
                    detail: viewModel.detail, card: preloadTask.partialMedia)
                  let target: MediaInfo?
                  if let reused = Self.heroPreloadedJumpTarget(
                    preloadedTarget: preloadTask.tmdbTarget,
                    isBackendConfirmed: preloadTask.backendConfirmedTMDBTarget != nil,
                    targetMedia: targetMedia)
                  {
                    target = reused
                  } else if waitsForIdentification,
                    preloadTask.isTMDBUnrecognized(
                      for: viewModel.detail,
                      season: .some(
                        MediaActionHandler.mappingMedia(
                          for: viewModel.detail, card: preloadTask.partialMedia
                        ).season))
                  {
                    // 刚等完的识别已按当前片名、年份和类型确认没有匹配，直接提示。
                    if attempt?.canPublish ?? true {
                      mediaActionHandler.showTMDBNotFoundAlert = true
                    }
                    target = nil
                  } else {
                    // 编号直接在条目上时按条目身份处理并带来源；否则优先用预载编号，
                    // 两边都没有时按完整详情的片名和年份识别（由 getTMDBJumpTarget 按需绑定 source 进度）。
                    target = await mediaActionHandler.getTMDBJumpTarget(
                      for: targetMedia,
                      targetTmdbId: MediaIdentifier.validNumericIdentifier(preloadTask.tmdbId),
                      useSharedMapping: !waitsForIdentification,
                      mappingMedia: MediaActionHandler.mappingMedia(
                        for: viewModel.detail, card: preloadTask.partialMedia),
                      routeSourceSeason: MediaActionHandler.routeSourceSeason(
                        for: viewModel.detail, card: preloadTask.partialMedia),
                      source: actionSource,
                      attempt: attempt
                    )
                  }
                  if let target {
                    let images = viewModel.detail.imageURLs(using: apiService)
                    navigationCoordinator.push(
                      target,
                      loadingPosterURL: images.poster,
                      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
                        for: viewModel.detail, using: apiService),
                      ifCurrent: navigationSource
                    )
                  }
                }
              }) {
                Label(
                  title: { Text("TMDB") },
                  icon: {
                    LoadingIcon(systemImage: AppSymbol.link, isLoading: isButtonLoading)
                  }
                )
                .foregroundColor(.primary)
                .opacity(isEntryLoading ? 0.35 : 1)
              }
              .transition(.opacity)
              .accessibilityValue(isEntryStillLoading || isButtonLoading ? "加载中" : "")
              .focused($focusedAuxiliaryHeader, equals: .tmdb)
            } else if keepsReplacedSourceButtons, replacedSourceShowsTMDB {
              // 来源页的 TMDB 按钮：只在替换后的首帧摆着，随即淡出，豆瓣或来源按钮在原位淡入。
              Button(action: {}) {
                Label(title: { Text("TMDB") }, icon: { Image(systemName: AppSymbol.link) })
                  .foregroundColor(.primary)
                  .opacity(isEntryLoading ? 0.35 : 1)
              }
              .disabled(true)
              .accessibilityHidden(true)
              .transition(.opacity)
            }

            // 豆瓣跳转按钮：固定占位，解析中就灰着转圈，解析好才可点。
            // 用 tvOS 原生的 `.disabled` 变灰并跳过焦点，不学 TMDB 按钮那种「仍可聚焦 + 点击拦截」。
            let doubanButtonState = viewModel.doubanJumpButtonState
            if doubanButtonState != .hidden, !keepsReplacedSourceButtons {
              let isDoubanButtonReady = doubanButtonState == .ready
              Button {
                guard allowsRequests, isDoubanButtonReady,
                  let doubanTarget = viewModel.doubanJumpTarget
                else { return }
                let navigationSource = navigationCoordinator.sourceToken()
                let images = viewModel.detail.imageURLs(using: apiService)
                navigationCoordinator.push(
                  doubanTarget,
                  loadingPosterURL: images.poster,
                  sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
                    for: viewModel.detail, using: apiService),
                  ifCurrent: navigationSource
                )
              } label: {
                Label(
                  title: { Text("豆瓣") },
                  icon: {
                    LoadingIcon(
                      systemImage: AppSymbol.link,
                      isLoading: doubanButtonState == .pending)
                  }
                )
                .foregroundStyle(isDoubanButtonReady ? Color.primary : Color.secondary)
              }
              .disabled(!isDoubanButtonReady || isEntryLoading)
              .transition(.opacity)
              .accessibilityValue(
                doubanButtonState == .pending
                  ? "加载中" : (doubanButtonState == .unavailable ? "不可用" : ""))
              .focused($focusedAuxiliaryHeader, equals: .douban)
            }

            // 来源条目按钮：从 Bangumi / AniList 卡片进来时直接打开来源详情页，不随季切换。
            if !keepsReplacedSourceButtons,
              let sourceJumpTarget = viewModel.sourceJumpTarget,
              let sourceTitle = viewModel.sourceJumpButtonTitle
            {
              Button {
                guard allowsRequests, !isEntryLoading else { return }
                let navigationSource = navigationCoordinator.sourceToken()
                let images = viewModel.detail.imageURLs(using: apiService)
                navigationCoordinator.push(
                  sourceJumpTarget,
                  loadingPosterURL: images.poster,
                  sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
                    for: viewModel.detail, using: apiService),
                  ifCurrent: navigationSource
                )
              } label: {
                Label(
                  title: { Text(sourceTitle) },
                  icon: { Image(systemName: AppSymbol.link) }
                )
                .foregroundColor(.primary)
                .opacity(isEntryLoading ? 0.35 : 1)
              }
              .disabled(isEntryLoading || !allowsRequests)
              .accessibilityValue(
                isEntryStillLoading ? "加载中"
                  : (preloadTask.isDetailFailed || !allowsRequests ? "不可用" : ""))
              .transition(.opacity)
              .focused($focusedAuxiliaryHeader, equals: .source)
            }

            /* 暂停 Hero 媒体库跳转。恢复时同步打开初始化中的 allowsLibraryJump。
            let libraryJumpState = viewModel.libraryJumpState
            if libraryJumpState != .hidden {
              // 已入库：打开媒体服务器 App（与媒体库页「跳转媒体库」同一个深链和图标）。
              // 首页带入库快照时首帧先给 pending，深链到了再可点，不在页面就绪后凭空出现。
              let libraryAppURL = libraryJumpState.url
              Button {
                guard allowsRequests, apiService.playbackAvailability.canReadMediaRows, !isEntryLoading, let libraryAppURL else { return }
                openURL(libraryAppURL) { accepted in
                  if !accepted {
                    notificationManager.show(message: MediaLibraryAppLink.openFailureMessage, type: .error)
                  }
                }
              } label: {
                Image(systemName: AppSymbol.openInLibrary)
                  .foregroundColor(libraryAppURL != nil ? .primary : .secondary)
                  .opacity(isEntryLoading ? 0.35 : 1)
              }
              // 只有图标的按钮用正圆，系统默认是胶囊。
              .buttonBorderShape(.circle)
              .disabled(libraryAppURL == nil || isEntryLoading || !allowsRequests)
              .accessibilityLabel("跳转媒体库")
              .accessibilityValue(
                isEntryStillLoading || libraryJumpState == .pending
                  ? "加载中" : (libraryJumpState == .unavailable ? "不可用" : ""))
              .transition(.opacity)
              .focused($focusedAuxiliaryHeader, equals: .library)
            }
            */

            if canSearchResources {
              // 搜索资源、搜索字幕收进一个圆形按钮的菜单；选哪种搜索后在二级菜单里选站点再搜，不用来回切换。
              Menu {
                Group {
                  Menu {
                    let waiting = viewModel.siteFilter.isWaitingForSites(for: .resource)
                    Button {
                      guard allowsRequests, !isEntryLoading else { return }
                      guard case .sites(let sites) = viewModel.siteFilter.submission(for: .resource),
                        let request = mediaActionHandler.searchResourcesTarget(for: viewModel.detail, sites: sites)
                      else { return }
                      navigateFromSecondPage(to: request)
                    } label: {
                      Label(waiting ? "正在加载站点…" : "开始搜索", systemImage: AppSymbol.search)
                    }
                    .disabled(waiting || !viewModel.detail.hasResourceSearchTarget)
                    // 多选：点站点不收起菜单，勾好再按「开始搜索」。
                    SearchSiteSelectionMenuItems(viewModel: viewModel.siteFilter)
                      .menuActionDismissBehavior(.disabled)
                  } label: {
                    Label {
                      Text("搜索资源")
                      Text(viewModel.siteFilter.siteButtonLabel)
                    } icon: {
                      Image(systemName: AppSymbol.search)
                    }
                  }
                  if canSearchSubtitles {
                    Menu {
                      let waiting = viewModel.siteFilter.isWaitingForSites(for: .subtitle)
                      Button {
                        guard allowsRequests, !isEntryLoading else { return }
                        guard case .sites(let sites) = viewModel.siteFilter.submission(for: .subtitle),
                          let request = mediaActionHandler.subtitleSearchRequest(for: viewModel.detail, sites: sites)
                        else { return }
                        navigateFromSecondPage(to: request)
                      } label: {
                        Label(waiting ? "正在加载站点…" : "开始搜索", systemImage: AppSymbol.search)
                      }
                      .disabled(waiting)
                      SearchSiteSelectionMenuItems(viewModel: viewModel.siteFilter)
                        .menuActionDismissBehavior(.disabled)
                    } label: {
                      Label {
                        Text("搜索字幕")
                        Text(viewModel.siteFilter.siteButtonLabel)
                      } icon: {
                        Image(systemName: AppSymbol.searchSubtitles)
                      }
                    }
                  }
                }
                // 加载期按钮仍可聚焦（与其他头部按钮一致），菜单项不可用。
                .disabled(!allowsRequests || isEntryLoading)
              } label: {
                Image(systemName: AppSymbol.searchMenu)
                  .foregroundColor(.primary)
                  .opacity(isEntryLoading ? 0.35 : 1)
              }
              .menuStyle(.button)
              // 只有图标的按钮用正圆，系统默认是胶囊。
              .buttonBorderShape(.circle)
              .focused($focusedButton, equals: .search)
              .transition(.opacity)
              .accessibilityLabel("搜索")
              .accessibilityValue(isEntryStillLoading ? "加载中" : "")
            }

            // 没有订阅和搜索权限时始终提供第二页入口；TMDB 跳转不参与兜底判断。
            if shouldShowOtherInfo {
              let entry = contentEntry
              Button(action: enterContentPage) {
                Label {
                  Text("其他信息")
                } icon: {
                  LoadingIcon(systemImage: AppSymbol.details, isLoading: entry == .loading)
                }
                .foregroundColor(.primary)
                .opacity(entry == .ready ? 1 : 0.35)
              }
              .focused($focusedButton, equals: .otherInfo)
              .transition(.opacity)
              .accessibilityLabel("其他信息")
              .accessibilityValue(entry == .loading ? "加载中" : (entry == .unavailable ? "不可用" : ""))
            }
          }
          // 按钮文字一律单行：按钮多时宁可截断，也不折成两行撑高按钮。
          .lineLimit(1)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: heroButtonsAnimationKey)
          .onChange(of: subscriptionLabel, initial: true) { _, label in
            if !label.loading { viewModel.settleMovieButton() }
          }
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isEntryLoading)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: preloadTask.fullDetail != nil)
          // 首帧按来源页摆好，推迟一轮主线程再换成本页的跳转按钮：同一轮改会和首帧合并，看不到动画。
          // 变化走上面的按钮动画。
          .onAppear {
            guard showsReplacedSourceButtons else { return }
            DispatchQueue.main.async { showsReplacedSourceButtons = false }
          }
          // 刚揭示按钮时布局已经确定，不回放隐藏期间的插入和让位动画。
          .transaction(value: settlingHeroButtons) {
            $0.animation = nil
            $0.disablesAnimations = true
          }
        }
        .padding(.bottom, 40)
        .frame(maxWidth: UIScreen.main.bounds.width * 0.62, alignment: .leading)
        .animation(.easeInOut(duration: 0.3), value: isEntryLoading)

        Spacer()

        // Right Side: Cast & Director — Apple TV style
        VStack(alignment: .leading, spacing: 12) {
          if isEntryLoading {
            VStack(alignment: .leading, spacing: 12) {
              placeholderLine(width: 360)
              placeholderLine(width: 320)
            }
            .modifier(PlaceholderShimmer(isActive: !preloadTask.isDetailFailed))
            if reduceMotion && !preloadTask.isDetailFailed {
              // Reduce Motion 不扫高光：用静态文字传达加载，避免静止占位被读作卡死。
              Text("正在加载…")
                .font(.caption)
                .foregroundColor(.secondary)
            }
            if let entryStatusMessage {
              Text(entryStatusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
            }
          } else {
          let topActors = viewModel.heroTopActors
          let topStaff = viewModel.heroTopStaff

          if !topActors.isEmpty {
            (Text("主演  ")
              .foregroundColor(.secondary)
              + Text(topActors.compactMap { $0.name }.joined(separator: ", "))
              .foregroundColor(.primary))
              .font(.caption)
              .lineLimit(2)
              .transition(.opacity)
          }

          if !topStaff.isEmpty {
            ForEach(topStaff) { staff in
              (Text("\(staff.job)  ")
                .foregroundColor(.secondary)
                + Text(staff.names.joined(separator: ", "))
                .foregroundColor(.primary))
                .font(.caption)
                .lineLimit(2)
                .transition(.opacity)
            }
          }
          }
        }
        .animation(.easeInOut(duration: 0.3), value: isEntryLoading)
        // 演员分页补位晚到时淡入一次，不直接跳变；Reduce Motion 下保持静态。
        .animation(
          reduceMotion ? nil : .easeInOut(duration: 0.25), value: heroCreditsAnimationKey)
        .padding(.bottom, 40)
        .frame(width: 480, alignment: .leading)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      .focused($isHeroFocused)
    }
    .focusSection()
    .padding(.horizontal, 81)
    .frame(height: UIScreen.main.bounds.height * 0.94)
  }

  // MARK: - 分季订阅（使用预加载的 SubscribeSeasonViewModel）

  /// 预览时收起不可聚焦的分季占位及其行距，保留分季视图的加载任务。
  private func seasonSubscriptionSection(collapsed: Bool) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if let seasonVM = preloadTask.seasonViewModel {
        // 使用预加载的 SubscribeSeasonViewModel
        SubscribeSeasonContentView(
          viewModel: seasonVM,
          layout: .shelf,
          title: showContentPage ? "分季订阅" : nil,
          showBadges: showContentPage,
          loadsImages: true,
          seasonEntry: $requestsSeasonFocus,
          hostsSubscriptionActions: false,
          favoriteSeries: viewModel.favoriteTarget ?? viewModel.watchMarkTarget?.item,
          onSeasonTap: { season in
            let request = SubscribeSeasonRequest(
              mediaInfo: viewModel.detail,
              initialSeason: season.season_number,
              initialEpisodeGroup: seasonVM.selectedGroupId,
              seriesSource: viewModel.favoriteSeriesSource
            )
            navigateFromSecondPage(to: request)
          },
          onMoreTapped: {
            let request = SubscribeSeasonRequest(
              mediaInfo: viewModel.detail,
              initialSeason: nil,
              initialEpisodeGroup: seasonVM.selectedGroupId,
              seriesSource: viewModel.favoriteSeriesSource
            )
            navigateFromSecondPage(to: request)
          }
        )
      } else {
        // 分季信息尚在加载中
        FirstLoadIndicator(minHeight: nil)
          .padding()
      }
    }
    .frame(height: collapsed ? 0 : nil)
    .opacity(collapsed ? 0 : 1)
    .disabled(collapsed)
    .accessibilityHidden(collapsed)
    .id("seasonSubscriptionSection")
    .rowInsertion()
  }

  /// 「演员 / 职员」合并成一行，顶部胶囊切换；只有一类有内容时直接显示标题。
  ///
  /// 只渲染选中的那一类：另一类的卡片不在视图树里，不会加载头像，切走时已加载的图片随卡片一起释放。
  /// 切换后行回到开头，图片窗口的锚点同步清空，否则窗口仍停在上次浏览的位置，开头几张卡片拿不到图。
  @ViewBuilder
  private var creditsSection: some View {
    if let kind = creditKind {
      let kinds = MediaDetailCreditKind.available(
        hasCast: !viewModel.actorsPaginator.items.isEmpty,
        hasCrew: !viewModel.uniqueDirectors.isEmpty
      )
      VStack(alignment: .leading, spacing: 0) {
        if showContentPage || firstVisibleRow != "credits" {
          Group {
            if kinds.count > 1 {
              ShelfPicker(
                items: kinds,
                selection: Binding(
                  get: { creditKind },
                  set: { if let option = $0 { selectCreditKind(option) } }
                ),
                title: \.title
              )
              .font(.callout)
              .padding(.leading, 81)
              // 切换胶囊不上移，聚焦的人物卡长高后靠这段留白隔开。
              .padding(
                .bottom,
                PosterCardFocus.extraTopClearance(forImageSize: PersonCard.imageSize, existingInset: 25)
              )
            } else {
              Text(kind.title)
                .font(.callout)
                .bold()
                .foregroundStyle(.secondary)
                .focusLiftHeaderPart()
                .padding(.leading, 89)
            }
          }
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }

        ScrollViewReader { proxy in
          FocusedCardScrollView(inset: 81) {
            HStack(spacing: 40) {
              switch kind {
              case .cast:
                actorCards
              case .crew:
                directorCards
              }
            }
            .padding(.horizontal, 81)
            // 锚点包含左右内边距：滚回开头时保留 81pt 左边距，不让第一张卡贴着屏幕左边。
            .id(Self.creditsRowStartID)
            .padding(.top, 25)
            .padding(.bottom, 30)
            .onChange(of: focusedActorId) { _, newId in
              guard let newId else { return }
              actorImageAnchorId = newId
              apiService.mediaPreloader.focusDidMove(
                to: "person:\(newId)",
                stackID: navigationCoordinator.id
              )
              Task {
                await viewModel.actorsPaginator.loadMore(newId)
              }
            }
            .onChange(of: focusedDirectorId) { _, newId in
              guard let newId else { return }
              directorImageAnchorId = newId
              apiService.mediaPreloader.focusDidMove(
                to: "person:\(newId)",
                stackID: navigationCoordinator.id
              )
            }
          }
          .scrollClipDisabled()
          .focusSection()
          .onChange(of: kind) { _, _ in
            resetCreditImageAnchors()
            proxy.scrollTo(Self.creditsRowStartID, anchor: .leading)
          }
          // 退到职员后记住这个选择（含首次出现就是职员的情况）。
          .onChange(of: kind, initial: true) { _, newKind in
            if newKind == .crew, selectedCreditKind != .crew { selectedCreditKind = .crew }
          }
        }
        // 胶囊自带 zIndex(1)。翻到第二页时它从卡片位置往上滑入，卡片行必须盖在它上面，
        // 否则实心胶囊会在滑动途中挡住头像；纯文字标题本来就画在卡片下面，效果与之一致。
        .zIndex(2)
      }
      .focusLiftRow(cardImageSize: PersonCard.imageSize)
      // 出现/移除走统一的行过渡（插入延迟淡入、移除快速淡出并立即退出焦点）；
      // 切换演员/职员或分页补位不改变行的顺序，不会重播动画。
      .rowInsertion()
    }
  }

  @ViewBuilder
  private var actorCards: some View {
    let actors = viewModel.actorsPaginator.items
    FocusShelfCards(
      items: actors, anchorID: focusedActorId ?? actorImageAnchorId, width: PersonCard.imageSize.width
    ) { index, actor in
      PersonCard(
        person: actor,
        loadsImage: loadsHorizontalImage(
          at: index,
          in: actors,
          anchorID: actorImageAnchorId,
          cardKind: .person
        )
      ) {
        navigateFromSecondPage(to: actor)
      }
      .focused($focusedActorId, equals: actor.id)
      .compositingGroup()
      .contextMenu {
        Button {
          navigateFromSecondPage(to: actor)
        } label: {
          Label("详情", systemImage: AppSymbol.details)
        }
      }
    }
    switch viewModel.shelfTail(for: viewModel.actorsPaginator) {
    case .loading:
      RowLoadingTail(height: 315)
    case .retry:
      // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
      ShelfRetryTail(height: 315) {
        // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
        if let lastId = actors.last?.id {
          focusedActorId = lastId
        }
        viewModel.retryShelf(viewModel.actorsPaginator)
      }
    case .none:
      EmptyView()
    }
  }

  @ViewBuilder
  private var directorCards: some View {
    let directors = viewModel.uniqueDirectors
    FocusShelfCards(
      items: directors, anchorID: focusedDirectorId ?? directorImageAnchorId, width: PersonCard.imageSize.width
    ) { index, director in
      PersonCard(
        person: director,
        staffImageUrl: director.imageURLs(using: apiService).profile,
        loadsImage: loadsHorizontalImage(
          at: index,
          in: directors,
          anchorID: directorImageAnchorId,
          cardKind: .person
        )
      ) {
        navigateFromSecondPage(to: director)
      }
      .focused($focusedDirectorId, equals: director.id)
      .compositingGroup()
      .contextMenu {
        Button {
          navigateFromSecondPage(to: director)
        } label: {
          Label("详情", systemImage: AppSymbol.details)
        }
      }
    }
  }

  private func selectCreditKind(_ kind: MediaDetailCreditKind) {
    guard kind != creditKind else { return }
    // 同一次更新里先清锚点：新一行首次求值时就按开头计算图片窗口。
    resetCreditImageAnchors()
    selectedCreditKind = kind
  }

  private func resetCreditImageAnchors() {
    actorImageAnchorId = nil
    directorImageAnchorId = nil
  }

  /// 豆瓣「短评 / 影评」区块：顶部胶囊切换分类，下面是当前分类的横向卡片。
  /// 入口条件（版本 / 媒体类型 / 能否解析出豆瓣条目）不满足时整块不渲染，也不会发请求。
  @ViewBuilder
  private var doubanDiscussionSection: some View {
    if showsDoubanDiscussionSection {
      let kind = viewModel.doubanDiscussionKind
      let paginator = viewModel.doubanPaginator(for: kind)
      VStack(alignment: .leading, spacing: 0) {
        if showContentPage || firstVisibleRow != "doubanDiscussion" {
          // 与推荐页货架同一个选择器：焦点从上下相邻行移进来时落到当前选中的分类上。
          HStack(spacing: 20) {
            ShelfPicker(
              items: DoubanDiscussionEntry.Kind.allCases,
              selection: Binding(
                get: { viewModel.doubanDiscussionKind },
                set: { if let option = $0 { viewModel.selectDoubanDiscussion(option) } }
              ),
              title: { viewModel.doubanChipTitle(for: $0) }
            )
            // 换季识别新条目期间，评论行还挂着上一季的内容，用转圈图标提示正在识别新一季。
            if viewModel.isResolvingDoubanSource {
              SizedProgressView(diameter: Self.doubanResolveIndicatorSize)
                .accessibilityLabel("正在加载这一季的豆瓣评论")
            }
          }
          .font(.callout)
          .padding(.leading, 81)
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }

        ScrollViewReader { proxy in
          FocusedCardScrollView(inset: 81) {
            HStack(spacing: 40) {
              if paginator.items.isEmpty {
                // 加载中 / 失败 / 为空共用同一个状态卡，状态变化时焦点不丢。
                let status = doubanStatus(kind: kind, state: viewModel.doubanRowState(for: kind))
                ShelfStatusCard(
                  status: status,
                  size: CGSize(
                    width: DoubanDiscussionCard.cardWidth, height: DoubanDiscussionCard.cardHeight),
                  emptyIcon: AppSymbol.noComments, failedEmphasis: true, focusStyle: .button
                )
                  .focused($focusedDiscussionId, equals: Self.doubanStatusFocusID)
                if case .failed = status {
                  Button {
                    // 先把焦点交给状态卡：按下后按钮随即消失，焦点不能跟着掉出本区块。
                    focusedDiscussionId = Self.doubanStatusFocusID
                    viewModel.retryDoubanDiscussion()
                  } label: {
                    Label("重试", systemImage: AppSymbol.retry)
                  }
                }
              } else {
                FocusShelfCards(
                  items: paginator.items, anchorID: focusedDiscussionId ?? discussionAnchorId,
                  width: DoubanDiscussionCard.cardWidth
                ) { _, entry in
                  DoubanDiscussionCard(
                    entry: entry,
                    avatarURL: apiService.getDoubanCommentAvatarImageUrl(entry.avatar),
                    onTap: { selectedDoubanDiscussion = entry }
                  )
                  .focused($focusedDiscussionId, equals: entry.id)
                }
                if viewModel.doubanIsLoadingMore(for: kind) {
                  RowLoadingTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0)
                } else if viewModel.doubanHasError(for: kind) {
                  // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
                  ShelfRetryTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0) {
                    // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
                    if let lastId = paginator.items.last?.id {
                      focusedDiscussionId = lastId
                    }
                    viewModel.retryDoubanDiscussionNextPage()
                  }
                }
              }
            }
            .padding(.horizontal, 81)
            // 锚点包含左右内边距：滚回开头时保留 81pt 左边距，不让第一张卡贴着屏幕左边。
            .id(Self.doubanRowStartID)
            .padding(.top, 30)
            .padding(.bottom, 40)
          }
          .scrollClipDisabled()
          .focusSection()
          // 切换分类后从头展示，避免沿用上一类的横向滚动位置。
          .onChange(of: kind) { _, _ in
            discussionAnchorId = nil
            proxy.scrollTo(Self.doubanRowStartID, anchor: .leading)
          }
        }
        // 同演员行：滑入中的胶囊画在卡片下面，不挡卡片。
        .zIndex(2)
        .onChange(of: focusedDiscussionId) { _, newId in
          guard let newId, newId != Self.doubanStatusFocusID else { return }
          discussionAnchorId = newId
          Task { await viewModel.doubanPaginator(for: kind).loadMore(newId) }
        }
        // 焦点停在状态卡上时内容到了：把焦点交给第一张卡，状态卡被移除时焦点不会跳出本区块。
        .onChange(of: paginator.items.first?.id) { _, firstId in
          guard let firstId, focusedDiscussionId == Self.doubanStatusFocusID else { return }
          focusedDiscussionId = firstId
        }
      }
      .rowInsertion()
    }
  }

  private func doubanStatus(
    kind: DoubanDiscussionEntry.Kind, state: DoubanDiscussionRowState
  ) -> ShelfStatusCard.Status {
    switch state {
    case .failed: return .failed(kind.failureText)
    case .empty: return .empty(kind.emptyText)
    case .idle, .loading, .ready: return .loading("正在加载\(kind.title)…")
    }
  }

  @ViewBuilder
  private var recommendationsSection: some View {
    DetailMediaShelf(
      title: viewModel.recommendationsShelfTitle,
      rowID: "recommendations",
      paginator: viewModel.recommendPaginator,
      tail: viewModel.shelfTail(for: viewModel.recommendPaginator),
      onRetry: { viewModel.retryShelf(viewModel.recommendPaginator) },
      showContentPage: showContentPage,
      firstVisibleRow: firstVisibleRow,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      onTap: { navigateToMediaFromSecondPage($0) }
    )
  }

  /// 豆瓣推荐：与「类似」同一种货架，放在「TMDB推荐」上面。条目由详情页解析，设置里可以单独关闭。
  @ViewBuilder
  private var doubanRecommendationsSection: some View {
    if viewModel.hasDoubanRecommendations {
      DetailMediaShelf(
        title: "豆瓣推荐",
        rowID: "doubanRecommendations",
        paginator: viewModel.doubanRecommendPaginator,
        tail: viewModel.shelfTail(for: viewModel.doubanRecommendPaginator),
        onRetry: { viewModel.retryShelf(viewModel.doubanRecommendPaginator) },
        showContentPage: showContentPage,
        firstVisibleRow: firstVisibleRow,
        imageConfigurationIdentity: apiService.imageConfigurationIdentity,
        onTap: { navigateToMediaFromSecondPage($0) }
      )
    }
  }

  /// 来源推荐（Bangumi / AniList）：与「豆瓣推荐」同一种货架，放在豆瓣推荐下面、「TMDB推荐」上面。
  /// 只在从 Bangumi / AniList 卡片打开的页面出现，不受豆瓣开关控制，也不随季切换。
  @ViewBuilder
  private var sourceRecommendationsSection: some View {
    if viewModel.hasSourceRecommendations, let title = viewModel.sourceRecommendationsShelfTitle {
      DetailMediaShelf(
        title: title,
        rowID: "sourceRecommendations",
        paginator: viewModel.sourceRecommendPaginator,
        tail: viewModel.shelfTail(for: viewModel.sourceRecommendPaginator),
        onRetry: { viewModel.retryShelf(viewModel.sourceRecommendPaginator) },
        showContentPage: showContentPage,
        firstVisibleRow: firstVisibleRow,
        imageConfigurationIdentity: apiService.imageConfigurationIdentity,
        onTap: { navigateToMediaFromSecondPage($0) }
      )
    }
  }

  @ViewBuilder
  private var similarSection: some View {
    DetailMediaShelf(
      title: "类似",
      rowID: "similar",
      paginator: viewModel.similarPaginator,
      tail: viewModel.shelfTail(for: viewModel.similarPaginator),
      onRetry: { viewModel.retryShelf(viewModel.similarPaginator) },
      showContentPage: showContentPage,
      firstVisibleRow: firstVisibleRow,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      onTap: { navigateToMediaFromSecondPage($0) }
    )
  }
}

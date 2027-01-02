import Combine
import Foundation
import SwiftUI

struct GroupedStaff: Identifiable {
  let id: String
  let job: String
  let names: [String]
}

/// 解析豆瓣条目的两条外部入口。默认实现是「按 IMDb 编号搜豆瓣 → 后端名称识别」，测试注入替身。
@MainActor
protocol DoubanDiscussionLookups {
  /// 按 IMDb 编号搜豆瓣；nil 表示豆瓣没有对上的条目。
  func doubanID(imdbID: String) async throws -> String?
  /// 后端按片名（+季）识别豆瓣；`aliases` 是详情里已知的原始片名和别名。
  /// nil 表示没识别到。
  func doubanID(
    title: String, aliases: [String], year: String?, type: String?, season: Int?
  ) async throws -> String?
}

@MainActor
struct DefaultDoubanDiscussionLookups: DoubanDiscussionLookups {
  let apiService: APIService

  func doubanID(imdbID: String) async throws -> String? {
    try await DoubanDirectLookup.shared.doubanID(forIMDbID: imdbID)
  }

  func doubanID(
    title: String, aliases: [String], year: String?, type: String?, season: Int?
  ) async throws -> String? {
    try await apiService.recognizeDoubanID(
      title: title, aliases: aliases, year: year, type: type, season: season)
  }
}

/// MediaDetailView 的 ViewModel。
/// 仅负责：演职员、推荐、相似内容的加载。
/// 订阅状态、TMDB 识别、分季信息全部由 MediaPreloadTask 提供。
@MainActor
class MediaDetailViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var detail: MediaInfo
  /// 本次入栈时的路由媒体：来源信息、映射确认的季和导航季都从这里取，
  /// 不再回头读预载任务里的 `partialMedia`。
  private var routeMedia: MediaInfo

  // 界面背景稳定性控制
  @Published var backgroundUrl: URL?
  @Published var isUsingPosterAsBackdrop = false

  // 分页加载器
  private let relatedPeople: RelatedSuggestions
  let recommendPaginator: Paginator<MediaInfo>
  let similarPaginator: Paginator<MediaInfo>
  let actorsPaginator: Paginator<Person>
  /// 豆瓣短评（进入详情页即拉第一页，条件见 `DoubanDiscussionAvailability`）
  let doubanCommentsPaginator: Paginator<DoubanDiscussionEntry>
  /// 豆瓣影评（与 Web 一样按需加载：切到「影评」或短评为空时才请求）
  let doubanReviewsPaginator: Paginator<DoubanDiscussionEntry>
  /// 豆瓣推荐（「类似」行上面那一行）；条目与短评共用同一次解析。
  let doubanRecommendPaginator: Paginator<MediaInfo>
  /// 从豆瓣 / Bangumi / AniList 卡片打开 TMDB 详情页时，指向来源条目的推荐行。
  let sourceRecommendPaginator: Paginator<MediaInfo>
  /// 「短评 / 影评」区块当前展示的分类。
  @Published private(set) var doubanDiscussionKind: DoubanDiscussionEntry.Kind = .comment

  // 演职人员信息
  @Published var heroTopActors: [Person] = []
  @Published var heroTopStaff: [GroupedStaff] = []
  @Published var uniqueDirectors: [Person] = []

  /// 「跳转媒体库」按钮：已入库、且所在服务器能在 tvOS 打开 App（Emby、Plex）时 ready，带要打开的 App 深链
  /// 和这条深链是按哪个条目取得的。首页带入库快照时先 pending，深链到了再 ready，避免就绪后按钮才凭空出现；
  /// 确认服务器不支持时 hidden，取链接失败时保持可见的 unavailable。
  @Published private(set) var libraryJumpState: LibraryJumpButtonState = .hidden
  nonisolated enum LibraryJumpButtonState: Equatable {
    case hidden
    case pending
    case ready(URL, item: MediaServerItemRef)
    case unavailable

    var url: URL? {
      if case .ready(let url, _) = self { return url }
      return nil
    }

    /// 可点的深链是按哪个条目取得的（入库查询给的条目，或首页卡片的条目）。只用来判断请求失败时旧链接还能不能代表
    /// 这次查到的条目，不保证链接一定指向它：`/mediaserver/play` 按条目编号逐台查、取第一台查到的，
    /// 多台服务器编号撞上时可能给出别台的链接，回包也不带配置名可供核对，这是上游接口的限制（Web 同样如此）。
    var item: MediaServerItemRef? {
      if case .ready(_, let item) = self { return item }
      return nil
    }
  }
  /// 「跳转媒体库」按钮可点时打开的 App 深链。
  var libraryAppURL: URL? { libraryJumpState.url }
  /// 条目在（或无法确认不在）可在应用内播放的服务器上时，应用内播放的目标。
  @Published private(set) var inAppPlaybackTarget: PlaybackTarget?
  @Published private(set) var movieDiscSearchTarget: PlaybackTarget?
  @Published private var foundMovieDisc: DiscInventory?
  /// 电影在本人媒体库里的条目，包括只有蓝光原盘的。
  var movieServerTarget: PlaybackTarget? { moviePlayDecision?.target ?? inAppPlaybackTarget ?? movieDiscSearchTarget }
  /// 借用管理员登录读盘时，只播放本人媒体库里看得到的电影。
  var movieDisc: DiscInventory? { apiService.canReadLocalDisc || movieServerTarget != nil ? foundMovieDisc : nil }
  var displayedPlaybackTarget: PlaybackTarget? { inAppPlaybackTarget ?? movieDisc?.target() }
  /// 电视剧集列表的按集播放和试看，应用内播放可用时才有；这部剧不在媒体库里时也有（每集都可以试看）。
  /// 入库查询结束后才给出，集列表据此查每集能不能播，不会在还不知道入库条目时先把每集都当成不在库。
  @Published private(set) var episodePlayback: EpisodePlaybackSource?
  /// 剧的「继续播放」：按服务器上的观看记录从接着看的那一集开始（见 `PlaybackEpisodeProgress`）。
  /// nil 时详情页显示普通的「播放」（`inAppPlaybackTarget`）。
  @Published private(set) var seriesPlayAction: SeriesPlayAction?
  /// 电影的「播放」用哪一份文件和它的观看记录（见 `PlaybackCoordinator.movieSelection`）；读不到时为 nil，按 `inAppPlaybackTarget` 播。
  @Published private(set) var moviePlayDecision: MoviePlayDecision?
  /// 电影观看记录决定是否显示「继续播放」。分段时长不全时只显示文字。
  var movieWatchState: PlaybackWatchState? { moviePlayDecision?.watchState }
  var movieProgress: Double? { movieWatchState?.fraction }
  /// 这个播放目标的观看进度第一次读完（读到或读不到都算）。读完前「播放」按钮只有图标：
  /// 进度、集号读完一次写上，不先写「播放」再改成集号、再补进度条。播完后重读不清它，按钮照常显示上次的。
  @Published private(set) var isPlayLabelReady = false
  /// 集列表默认显示的季和停在哪一集：看过的剧停在接着看的那一集；没看过时是服务器上最新入库的那一季。
  @Published private(set) var episodeRowHint: EpisodeRowHint?
  /// 集行和「继续播放」补齐的默认顺序季目录。订阅不能把按季查询的结果当作整剧。
  @Published private(set) var episodeSeasons: [TmdbSeason]?

  func receivedEpisodeSeasons(_ seasons: [TmdbSeason], tmdbID: Int) {
    guard !isPopped, MediaDetailEpisodeSeasons.tmdbID(for: detail) == tmdbID,
      episodeSeasons == nil, !MediaDetailEpisodeSeasons.needsLookup(seasons, media: detail)
    else { return }
    episodeSeasons = seasons
  }

  /// 「继续播放」指向服务器上还没有的下一集时，按下请集列表打开那一集的面板（每次按下一个新请求）。
  @Published private(set) var episodePanelRequest: EpisodePanelRequest?

  /// 详情页同时观察设置、分季预载和相关内容。权限变化后只等待当前可见的首行。
  @Published private(set) var isRelatedRowReady = false
  var isFirstRowReady: Bool {
    guard hasAppliedFullDetail else { return false }
    if detail.type == "电视剧", !detail.isCollection, apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) {
      return preloadTask?.isSeasonDataLoaded == true
    }
    return isRelatedRowReady
  }

  // 视图模型与服务
  @Published var siteFilter: SiteFilterViewModel
  private let apiService: APIService

  /// 可变引用盒子：让 Paginator 闭包始终读取最新的 detail 值。
  /// init 时可能传入 partial data，applyFullDetail 会更新 box 内的值，
  /// 闭包通过 capture 这个 box（引用类型）自动读到 applyFullDetail 后的 detail。
  private final class DetailBox {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var value: MediaInfo
    init(_ v: MediaInfo) { value = v }
  }
  private let detailBox: DetailBox
  private var cancellables = Set<AnyCancellable>()
  /// 跟随应用内播放开关和后端版本的变化，出栈时停止。
  private var playbackAvailabilityObservation: AnyCancellable?
  private var libraryPageActive = true
  private var needsLibraryRecheck = false
  private var libraryLookupFailed = false
  /// 入库核对结束后再查远端预告片，不等待查盘和收藏补查。
  @Published private(set) var hasCheckedTrailerLibrary = false
  private var mediaServerExistsTask: Task<Void, Never>?
  private var cardInterest: CoalescingCache<MediaStatusQuery, MediaCardStatus>.PendingInterest?
  private var cardMappingObservation: AnyCancellable?
  private var initialLibraryLookup = LibraryLookup.existingCard
  private let allowsLibraryJump: Bool
  /// 批查和详情单独查库都能结束等待。首位一旦交给其他操作，后到的播放入口只在左侧插入。
  enum CardButtonState { case standard, checking, fallback }
  @Published private(set) var cardButtonState: CardButtonState = .standard
  var settlingCardStatus: Bool { cardButtonState == .checking }
  /// 入库只决定首帧是否预留播放位置。可点的目标仍由完整详情和播放目录决定。
  @Published private(set) var showsPlayButtonPlaceholder = false
  /// 电影的入库查询结论。头部订阅按钮等它有结论才停转，新建订阅也按它决定默认是不是洗版。
  enum MovieLibraryState { case checking, absent, present }
  @Published private(set) var movieLibrary = MovieLibraryState.checking
  /// 媒体服务器响应慢时，订阅按钮最多为入库查询等这么久。
  static let movieLibraryWait: Duration = .seconds(3)
  private var movieLibraryDeadline: Task<Void, Never>?
  private var movieLibraryRefresh: Task<Void, Never>?
  private var subscriptionObservation: AnyCancellable?
  private var movieLibraryItem: MediaServerItemRef?
  /// 同步表可能仍返回已删除的条目。只有播放侧重新核实这份副本才能解除否定。
  private var rejectedMovieItems = Set<MediaServerItemRef>()
  /// 静默查库成功前已开始的进度读取仍可发布续播点，但不能凭旧文件恢复洗版。
  private var supersededMovieProgressID: UUID?
  /// 订阅按钮已经停转。之后重查入库不再转圈，查到新结果直接换字。
  private var hasSettledMovieButton = false
  private var seriesProgressTask: Task<PlaybackTarget?, Never>?
  /// 本轮首屏决定已交给播放或选项面板，后到的跨服续播点不再改变它。
  private var headerSelectionFrozen = false
  /// 剧的观看进度这一次读完、定下了「继续播放」（含没有能接着看的）。没定下时头部的「播放」等它定下再按结果做，
  /// 不按服务器的观看记录直接播（见 `playFromHeader`）。每次重读、换播放目标时重来。
  private var seriesProgressDecided = false
  /// 正在进行的那次观看进度读取（`startWatchProgressLoad` 每次换新的）；读完或被取代后清掉。
  private var seriesProgressLoadID: UUID?
  /// 集索引在读取途中又变了：这次读完再按新的集索引重算一次（见 `reloadProgressAfterIndexChange`）。
  private var seriesProgressReloadPending = false
  /// 本轮读取尚未发布时，集列表可能已证实某台服务器的清单不完整。
  private var incompleteProgressSources = Set<PlaybackServer.Destination>()
  #if TESTING
    /// 测试用：开始过几次观看进度读取。
    private(set) var seriesProgressLoadCountForTesting = 0
    func waitForMediaServerCheckForTesting() async { await mediaServerExistsTask?.value }
    func waitForSeriesProgressForTesting() async { _ = await seriesProgressTask?.value }
    /// 测试用：头部「播放」现在能不能直接按已有的结论做。
    var isSeriesProgressDecidedForTesting: Bool { seriesProgressDecided }
  #endif
  /// 页面已出栈（`cancelForPop`）：头部「播放」还在等结论时不再重读、不再起播。
  private var isPopped = false
  /// 播放结束（回到详情页）时重读观看进度，「继续播放」跟着变到下一集。出栈时停止。
  private var playbackEndObservations = Set<AnyCancellable>()
  private var relatedContentTask: Task<Void, Never>?
  private var relatedContentChildTasks: [Task<Void, Never>] = []
  /// 已发起过首屏请求的分类；离页前不会自动重发，失败只能由用户在状态卡上重试。
  private var requestedDoubanKinds: Set<DoubanDiscussionEntry.Kind> = []
  /// 出栈时冻结的两行展示：取消分页会同时清掉首屏状态和尾部加载态，退场画面要停在最后一帧。
  private struct FrozenDoubanRowDisplay {
    let state: DoubanDiscussionRowState
    let isLoadingMore: Bool
    let hasError: Bool
  }
  private var frozenDoubanRows: [DoubanDiscussionEntry.Kind: FrozenDoubanRowDisplay] = [:]
  /// 离场后货架行尾的展示状态；键是分页器身份，页面正常时为空。
  private var frozenShelfTails: [UUID: DetailShelfTail] = [:]
  /// 用户亲手切换过分类后，不再因为短评为空自动改看影评。
  private var hasUserChosenDoubanKind = false
  /// 解析出的豆瓣条目；短评/影评分页器从盒子里读，详情换过条目时整块重来。
  private let doubanSourceBox: DoubanSourceBox
  /// 豆瓣条目解析任务（IMDb 直查 / 名称识别）。只在详情页进入后启动，预载不参与。
  private var doubanResolutionTask: Task<Void, Never>?
  /// 是否已解析到可用的豆瓣条目。
  @Published private(set) var hasDoubanDiscussionSource = false
  /// 这一页没有任何可用豆瓣条目的原因；有条目或还没有结论时为 nil。短评区块据此显示说明或可重试的失败卡。
  private enum MissingDoubanSourceReason { case notFound, failed }
  @Published private var missingDoubanSourceReason: MissingDoubanSourceReason?
  /// 是否正在解析豆瓣条目：换季重解析期间 Hero 豆瓣按钮继续挂着并转圈，不整块消失。
  @Published private(set) var isResolvingDoubanSource = false
  /// 豆瓣解析的代际：取消或重新发起时推进，旧任务完成时据此丢弃，避免旧季结果落到新季页面。
  private var doubanResolutionGeneration: UInt64 = 0
  /// 上一次解析出的条目：换季重解析期间让跳转按钮保持挂载。
  private var lastResolvedDoubanSource: DoubanDiscussionResolution?
  /// 普通 TMDB 页「豆瓣」按钮固定指向第一次识别成功的条目；不随季切换，也不复用推荐固定条目。
  private var fixedDoubanJumpSource: DoubanDiscussionResolution?
  /// 这条媒体已经开始过豆瓣解析；详情换条目时清掉。
  @Published private var hasStartedDoubanResolution = false
  /// 剧集行报不出默认顺序的季号（选着剧集组，或季目录读完为空、读失败）：还在等季号的电视剧暂时不会开始豆瓣解析。
  /// 剧集行报不出默认顺序季号时对应的 TMDB 编号（与剧集行 `.id(episodeTMDBID)` 对齐）。
  /// 同一部剧作废来源或身份变化但 TMDB 编号不变时，剧集行不会重建也不会重报，保留该编号下的结论；
  /// 换成不同 TMDB 编号或非剧集时自动失效，不在 `resetDoubanDiscussion()` 里无条件清空。
  @Published private var episodeRowCannotReportSeasonTMDBID: Int?

  var awaitingFullSeasonList: Bool {
    guard let id = MediaDetailEpisodeSeasons.tmdbID(for: detail) else { return false }
    return episodeSeasons == nil && episodeRowCannotReportSeasonTMDBID != id
  }
  /// 豆瓣推荐是否已经发起过（重置时清掉，重新解析后再发）。
  @Published private(set) var hasDoubanRecommendationsSource = false
  private var hasRequestedDoubanRecommendations = false
  /// 卡片自带 tmdb_id、来源季 ≥ 2 时，完整详情应用后后台确认一次 TMDB 季。
  private var routeSeasonConfirmationTask: Task<Void, Never>?
  private var hasRequestedRouteSeasonConfirmation = false
  #if TESTING
    /// 测试用：后台季确认是否已经发起过（失败/取消后会复位）。
    var hasRequestedRouteSeasonConfirmationForTesting: Bool {
      hasRequestedRouteSeasonConfirmation
    }
  #endif
  /// 来源推荐（Bangumi / AniList）是否已经发起过：完整详情应用后加载一次，不随季切换。
  @Published private(set) var hasSourceRecommendationsSource = false
  private var hasRequestedSourceRecommendations = false
  /// 这次详情页来自哪个豆瓣 / Bangumi / AniList 条目；完整详情换了条目时作废。
  @Published private(set) var tmdbRouteOrigin: TMDBRouteOrigin?
  private let doubanLookups: any DoubanDiscussionLookups
  /// 用户在剧集行亲手选过的季；没选过时按导航季（映射/识别给出的季号）解析。
  private var seasonOverride: Int?
  private var hasSeasonOverride = false
  /// 最近一次**有结论**的解析季（成功、确认没有、失败）。用来判断是否值得因换季重新解析。
  /// 每次写入都清掉失败标记：标记只属于写入时的这一季。
  private var lastResolutionSeason: Int? {
    didSet { lastResolutionFailed = false }
  }
  /// `lastResolutionSeason` 这一季上次解析是出错（不是确认没有）。页面可能还显示着上一季或兜底条目，
  /// 重新进入页面时据此再试一次。
  private var lastResolutionFailed = false
  /// 正在解析的季；取消或完成后清空。用来区分「在途」和「已有结论」，取消后同一季仍可重试。
  private var resolvingSeason: Int?
  /// 已经确认「这一季没有豆瓣条目」的季 → 结论时间。来源和识别都给出了结论后，
  /// 同一季重入不再重跑解析；结论只沿用识别/映射未命中缓存的有效期（1 小时），
  /// 缓存过期后允许再查一次。电影和无季号用 `nil` 作键。
  private var missingDoubanSeasons: [Int?: Date] = [:]
  /// 「查空」结论的有效期，与 `SessionCacheLifetime.mediaRecognitionMiss` / `mappingMiss` 一致。
  private static let missingDoubanSourceLifetime: TimeInterval = 3600
  /// 当前时间源：测试注入后可以验证成果有效期，生产用 `Date.init`。
  private let now: () -> Date
  /// 正在做的「确认映射」复查；切季或换目标时取消并替换，旧目标的结论不能吞掉新目标。
  private var confirmedMappingRecheckTask: Task<Void, Never>?
  private var confirmedMappingRecheckGeneration: UInt64 = 0

  /// 可变引用盒子：让分页器闭包读到解析结果，解析完成前是 nil（闭包按「取消」处理）。
  private final class DoubanSourceBox {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var value: DoubanDiscussionResolution?
    init() {}
  }

  /// 豆瓣推荐第一次加载时固定下来的条目。切换季后推荐继续属于原条目，翻页也按它请求。
  private final class PinnedDoubanSourceBox {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var value: DoubanDiscussionResolution?
    init() {}
  }

  /// 来源推荐分页器读取的导航来源；来源作废后清空，闭包按「取消」处理。
  private final class RouteOriginBox {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var value: TMDBRouteOrigin?
    init() {}
  }

  private let pinnedDoubanSourceBox: PinnedDoubanSourceBox
  private let routeOriginBox: RouteOriginBox
  init(
    detail: MediaInfo,
    routeMedia: MediaInfo? = nil,
    apiService: APIService,
    doubanLookups: (any DoubanDiscussionLookups)? = nil,
    libraryItemHint: MediaServerItemRef? = nil,
    libraryJumpSnapshot: LibraryJumpSnapshot? = nil,
    allowsLibraryJump: Bool = true,
    now: @escaping () -> Date = Date.init
  ) {
    self.detail = detail
    self.routeMedia = routeMedia ?? detail
    self.apiService = apiService
    self.libraryItemHint = libraryItemHint
    self.libraryJumpSnapshot = libraryJumpSnapshot
    self.cardDestination = (routeMedia ?? detail).libraryCardDestination
      ?? libraryJumpSnapshot.flatMap { apiService.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: $0.server)?.destination }
    self.allowsLibraryJump = allowsLibraryJump
    self.now = now
    self.doubanLookups = doubanLookups ?? DefaultDoubanDiscussionLookups(apiService: apiService)
    self.siteFilter = SiteFilterViewModel(apiService: apiService)
    let box = DetailBox(detail)
    self.detailBox = box
    let sourceBox = DoubanSourceBox()
    self.doubanSourceBox = sourceBox
    let pinnedSourceBox = PinnedDoubanSourceBox()
    self.pinnedDoubanSourceBox = pinnedSourceBox
    let routeOriginBox = RouteOriginBox()
    self.routeOriginBox = routeOriginBox

    // 预加载命中时容器首帧即揭示内容，这里同步安装背景避免首帧灰底；
    // 网络加载路径随后由 applyFullDetail 以动画升级为完整详情背景。
    let initialBackground = detail.imageURLs(using: apiService).backgroundTarget
    self.backgroundUrl = initialBackground.url
    self.isUsingPosterAsBackdrop = initialBackground.isPoster

    let people = RelatedSuggestions(scope: apiService.accountData, people: true)
    self.relatedPeople = people

    // --- Paginator for Recommend ---
    // ⚠️ 闭包 capture box（引用类型），而非 capture init 时的 detail 值。
    // applyFullDetail 会更新 box.value，让闭包读取完整数据。
    var recommendSeenKeys = Set<String>()
    self.recommendPaginator = Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService, box] page in
        try await apiService.fetchMediaRecommendations(detail: box.value, page: page)
      },
      processor: { @MainActor items, newItems in
        let unique = MediaInfo.deduplicate(newItems, existingKeys: &recommendSeenKeys)
        if !unique.isEmpty {
          items.append(contentsOf: unique)
          return true
        }
        return false
      },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap(\.self)
      },
      onReset: { @MainActor in
        recommendSeenKeys.removeAll()
      },
      onPageLoaded: apiService.accountData.relatedMediaCollector()
    )

    // --- Paginator for Similar Media ---
    self.similarPaginator = .mediaSimilar(apiService: apiService) { box.value }

    // --- Paginator for Actors ---
    self.actorsPaginator = Paginator<Person>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService, box] page in
        try await apiService.fetchMediaActors(detail: box.value, page: page)
      },
      processor: { @MainActor items, newItems in
        let initialCount = items.count
        items = StaffManager.mergeActors(existing: items, newBatch: newItems)
        return items.count > initialCount
      },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).profile].compactMap(\.self)
      },
      onPageLoaded: { items in people.collectPersons(items, source: box.value.source) }
    )

    self.doubanCommentsPaginator = Self.makeDoubanDiscussionPaginator(
      kind: .comment, sourceBox: sourceBox, apiService: apiService)
    self.doubanReviewsPaginator = Self.makeDoubanDiscussionPaginator(
      kind: .review, sourceBox: sourceBox, apiService: apiService)
    self.doubanRecommendPaginator = Self.makeDoubanRecommendPaginator(
      sourceBox: sourceBox, pinnedSourceBox: pinnedSourceBox, apiService: apiService)
    self.sourceRecommendPaginator = Self.makeSourceRecommendPaginator(
      routeOriginBox: routeOriginBox, apiService: apiService)

    // --- Forward Paginator Updates ---
    self.recommendPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.similarPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.actorsPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.doubanCommentsPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.doubanReviewsPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.doubanRecommendPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.sourceRecommendPaginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    self.siteFilter.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    apiService.accountData.changes(for: [.simplifySingleSeason])
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    // 设置页关掉豆瓣开关后，已经打开的详情页要立刻跟着隐藏（或打开后补一次解析）。
    apiService.accountData.changes(for: [.doubanComments, .doubanRecommendations])
      .sink { [weak self] _ in self?.doubanPreferencesDidChange() }
      .store(in: &cancellables)

    // 详情页可能留在另一个标签页的导航栈里，也可能在读到后端设置之前就打开了（比如从 Top Shelf 冷启动直接进来），
    // 设置里的开关或后端版本变了都要重新判断播放入口。
    playbackAvailabilityObservation = Publishers.Merge3(
      NotificationCenter.default.publisher(for: PlaybackPreferences.inAppPlaybackDidChangeNotification).map { _ in () },
      apiService.backendVersionChanges
        .prepend(apiService.backendVersion)
        // 同一数字版本从缓存变为已确认后，旧版关闭播放或媒体库权限边界变化都需要重新核对入口。
        .removeDuplicates { [weak apiService] old, new in
          let user = apiService?.currentUser
          let oldPolicy = AccessPolicy(user: user, version: old)
          let newPolicy = AccessPolicy(user: user, version: new)
          return old.readable == new.readable
            && old.confirmedSupports(ManualWatchMarks.minimumVersion)
              == new.confirmedSupports(ManualWatchMarks.minimumVersion)
            && oldPolicy.canAccessLibrary == newPolicy.canAccessLibrary
            && oldPolicy.canAccessLibraryForReading == newPolicy.canAccessLibraryForReading
            && oldPolicy.canCheckLibraryExists == newPolicy.canCheckLibraryExists
        }
        .dropFirst()
        .map { _ in () },
      apiService.mediaServerAvailabilityChanges.handleEvents(receiveOutput: { [weak self] in
        self?.resetLibraryPlayback()
      })
    )
    // 同一次设置刷新可能同时改变数字版本和本地库能力，旧目标同步撤销，下一轮只查一次。
    .debounce(for: .zero, scheduler: DispatchQueue.main)
    .sink { [weak self] in self?.inAppPlaybackAvailabilityDidChange() }

    apiService.sessionScope.playbackCoordinator.libraryDestinationsRemoved
      .sink { [weak self] removed in
        guard let self, !self.isPopped else { return }
        if let source = removed.first(where: { server in
          if let destination = self.cardDestination { return server.destination == destination }
          return self.libraryJumpSnapshot?.server == server.name
        }) {
          // 目录晚于卡片到达时也记住旧目标，同名替换不能继承这张卡的确认。
          self.cardDestination = source.destination
          self.objectWillChange.send()
          if let snapshot = self.libraryJumpSnapshot, snapshot.isConfirmedByNavigation,
            let item = self.movieLibraryItem, snapshot.matches(item) {
            self.recordMovieLibraryItem(nil)
            if self.libraryPageActive { self.refreshMovieLibraryForSubscription() }
            else { self.needsLibraryRecheck = true }
          }
          return
        }
        // 卡片只认进入详情时的服务器。推荐和搜索可以重新定位到当前目录中的副本。
        guard self.routeMedia.libraryCardServer == nil, self.needsFavoriteLookup,
          let target = self.libraryFavorite.target, removed.contains(where: { $0.name == target.server }) else { return }
        self.libraryFavorite = .lookup()
        self.recheckLibraryWhenVisible()
      }.store(in: &cancellables)

    apiService.sessionScope.libraryContentChanges.sink { [weak self] change in
      guard let self, !self.isPopped, change.concerns(self.detail) else { return }
      self.mediaServerExistsTask?.cancel()
      self.movieLibraryRefresh?.cancel()
      self.cancelProgressLoad()
      self.recheckLibraryWhenVisible()
    }.store(in: &cancellables)

    if let card = confirmedMovieCard { recordMovieLibraryItem(card) }
    installHintBasedHeaderState()
    if let identity = self.routeMedia.identity, identity.source != "themoviedb",
      let type = MediaIdentifier.normalizedTMDBType(self.routeMedia.type), libraryItemHint == nil, libraryJumpSnapshot == nil {
      // 预载映射与完整详情并行。详情到达前只记录重查方式，不按卡片直接创建播放目标。
      cardMappingObservation = apiService.sessionScope.cardStatusInvalidations.sink { [weak self] mapping in
        guard let self, let mapping, mapping.identity == identity, mapping.type == type else { return }
        // 已展示的卡片目标可能还在核对。若编号失效，补查也要使用刚确认的来源映射。
        self.initialLibraryLookup = .resolvedMapping
        guard self.hasAppliedFullDetail, self.inAppPlaybackTarget == nil, self.detailStatusQuery != nil,
          self.apiService.playbackAvailability.offers(mediaType: self.detail.type)
            || self.needsFavoriteLookup || self.needsMovieLibrary else { return }
        self.recheckLibraryWhenVisible(.resolvedMapping)
      }
    }
  }

  /// 与映射查询用同一季，保留完整详情补齐的片名和年份。
  private var sourceLookupSeason: Int? {
    guard detail.type == "电视剧", detail.identity?.source != "themoviedb",
      libraryItemHint == nil, libraryJumpSnapshot == nil else { return nil }
    return MediaActionHandler.routeSourceSeason(for: detail, card: routeMedia)
  }

  /// 首页的服务器快照有独立的条目归属和名称核对，不能由普通卡片缓存替代。
  private var detailStatusQuery: MediaStatusQuery? {
    guard libraryItemHint == nil, libraryJumpSnapshot == nil, apiService.canReadCardStatus,
      routeMedia.identity != nil, routeMedia.identity == detail.identity,
      MediaIdentifier.normalizedTMDBType(routeMedia.type) == MediaIdentifier.normalizedTMDBType(detail.type)
    else { return nil }
    return MediaStatusQuery(detail, sourceSeason: sourceLookupSeason)
  }

  private var cardQuery: MediaStatusQuery? {
    guard let detailStatusQuery, routeMedia.season == detailStatusQuery.season else { return nil }
    return MediaStatusQuery(routeMedia)
  }

  private var canPreviewCardPlayback: Bool {
    apiService.playbackAvailability.offers(mediaType: detail.type)
      && !apiService.sessionScope.playbackCoordinator.hasKnownUnavailableCatalog
  }

  /// 目标已有自己的状态时优先使用。来源命中只影响布局，不当成目标的入库结果。
  private var layoutQuery: MediaStatusQuery? {
    guard let query = cardQuery else { return nil }
    let cache = apiService.sessionScope.mediaCardStatuses
    if cache.cachedValue(for: query) != nil || cache.pendingLoad(for: query) != nil { return query }
    return routeMedia.sourceCardStatusQuery ?? query
  }

  /// 不让辅助查询拖住标题、背景或详情加载。超过转场内的短暂窗口就正常揭示操作行。
  func settleCardStatus() async {
    guard settlingCardStatus, !isPopped else { return }
    let query = layoutQuery
    let status: MediaCardStatus? = await PlaybackMetadataLookup.withinTimeout(.milliseconds(150)) { [apiService] in
      guard let query else { return nil }
      return try? await apiService.existingCardStatus(for: query)
    }
    guard !Task.isCancelled, !isPopped, settlingCardStatus else { return }
    if status?.item != nil, query == layoutQuery, canPreviewCardPlayback {
      showsPlayButtonPlaceholder = true
    }
    finishCardStatus()
  }

  private func finishCardStatus() {
    guard settlingCardStatus else { return }
    cardButtonState = showsPlayButtonPlaceholder || inAppPlaybackTarget != nil ? .standard : .fallback
  }

  private func installHintBasedHeaderState() {
    if apiService.playbackAvailability.offers(mediaType: detail.type) {
      showsPlayButtonPlaceholder = libraryItemHint != nil
      if let query = layoutQuery, canPreviewCardPlayback {
        let cache = apiService.sessionScope.mediaCardStatuses
        showsPlayButtonPlaceholder = cache.cachedValue(for: query)?.item != nil
        if !showsPlayButtonPlaceholder {
          cardInterest = cache.reservePendingLoad(for: query)
          if cardInterest != nil { cardButtonState = .checking }
        }
      }
    }
    guard allowsLibraryJump, apiService.playbackAvailability.canReadMediaRows,
      let snapshot = libraryJumpSnapshot, jumpSnapshotSupportsAppLink != false else { return }
    // 只有导航时已确认属于当前作品的精确深链才能首帧可点；按同名识别进来的卡片
    // 还要等详情页核对服务器和条目，避免跳到另一部同名作品。
    if let appLink = snapshot.appLink, snapshot.isConfirmedByNavigation {
      libraryJumpState = .ready(appLink, item: snapshot.itemRef)
    } else {
      libraryJumpState = .pending
    }
    // 不在这里发起入库查询：沿用完整详情应用后的原有核对时序，避免用不完整编号构造临时播放目标。
  }

  /// 入库查询、跳转链接和进度都依赖当前可见的服务器。新查询失败时也不能沿用旧目标。
  private func resetLibraryPlayback() {
    movieLibraryRefresh?.cancel()
    // 收藏入口也跟着本地库的可用状态变，从卡片进来的没有别的已发布属性会变。
    objectWillChange.send()
    libraryFavorite = .lookup()
    if case .server(let destination) = libraryItemHint?.origin,
      !apiService.sessionScope.playbackCoordinator.isCurrentDestination(destination) {
      libraryItemHint = nil
    }
    setLibraryJumpState(.hidden)
    guard hasAppliedFullDetail else {
      installHintBasedHeaderState()
      return
    }
    hasCheckedTrailerLibrary = false
    mediaServerExistsTask?.cancel()
    cancelProgressLoad()
    episodePlayback = nil
    movieDiscSearchTarget = nil
    installPlaybackTarget(nil)
  }

  /// 应用内播放开关或后端版本变了：不再提供时立即收起播放入口；再重新查一次入库状态和播放目标，
  /// 可以提供时补回入口。正在进行的上一次查询被取代。
  private func inAppPlaybackAvailabilityDidChange() {
    if !apiService.playbackAvailability.canReadMediaRows { setLibraryJumpState(.hidden) }
    if !apiService.accessPolicy.canCheckLibraryExists {
      recordMovieLibraryItem(nil)
      movieLibraryRefresh?.cancel()
    }
    if !apiService.canUseFavorites && !apiService.canUseWatchMarks {
      libraryFavorite = .known(nil)
    }
    if !apiService.playbackAvailability.isEnabled() {
      episodePlayback = nil
      inAppPlaybackTarget = nil
      movieDiscSearchTarget = nil
      foundMovieDisc = nil
      endPlayButtonPlaceholder()
      seriesPlayAction = nil
      moviePlayDecision = nil
      isPlayLabelReady = false
      episodeRowHint = nil
    }
    // 播放目标只能由完整详情核对得出：首页快照不带完整编号，提前查会用卡片编号构造目标，
    // 一直沿用到第二次核对返回，期间详情已可播但可能漏掉完整详情里冲突的 IMDb 编号。
    recheckLibraryWhenVisible()
  }

  /// 切到设置时同步撤下失效目标，回到详情后只按最后的选择查一次。
  func setLibraryPageActive(_ active: Bool) {
    let returning = active && !libraryPageActive
    libraryPageActive = active
    if active && needsLibraryRecheck { recheckLibraryWhenVisible() }
    else if returning { retryFailedLibraryLookup() }
  }

  @discardableResult
  func retryFailedLibraryLookup() -> Bool {
    guard libraryLookupFailed, libraryPageActive, !isPopped, hasAppliedFullDetail else { return false }
    startMediaServerExistsCheck()
    return true
  }

  private func recheckLibraryWhenVisible(_ lookup: LibraryLookup = .fresh) {
    guard !isPopped, hasAppliedFullDetail else { return }
    needsLibraryRecheck = !libraryPageActive
    if libraryPageActive { startMediaServerExistsCheck(lookup) }
  }

  private enum LibraryLookup {
    case fresh, existingCard, resolvedMapping, subscription
  }

  private struct CardHit {
    let query: MediaStatusQuery
    let item: MediaServerItemRef
    let catalog: PlaybackServerCatalog

    /// 同号条目只有在确认了另一台服务器或补齐原来缺失的归属时，才是新的播放线索。
    func isReplacement(_ other: MediaServerItemRef) -> Bool {
      other.itemID != item.itemID || (other.server != nil && other.server != item.server)
    }
  }

  func refreshMovieDiscs() {
    guard hasAppliedFullDetail, detail.type == "电影", apiService.isValid else { return }
    foundMovieDisc = apiService.sessionScope.playbackCoordinator.cachedDiscs(for: detail)
  }

  private func startMediaServerExistsCheck(_ lookup: LibraryLookup = .fresh) {
    libraryLookupFailed = false
    hasCheckedTrailerLibrary = false
    movieLibraryRefresh?.cancel()
    mediaServerExistsTask?.cancel()
    // 来源映射补齐后会再查一次。按钮还没停转时继续等，不先写「订阅」再改成「洗版」。
    if movieLibrary == .absent, !hasSettledMovieButton { movieLibrary = .checking }
    mediaServerExistsTask = Task { [weak self] in
      await DetailLibrarySearch.$current.withValue(lookup == .existingCard ? DetailLibrarySearch() : nil) {
        await self?.loadMediaServerExists(lookup)
      }
      guard let self, !Task.isCancelled else { return }
      self.hasCheckedTrailerLibrary = true
      if self.awaitsMovieLibrary { self.setMovieLibraryPresence(false) }
      if self.detail.type == "电影", self.hasAppliedFullDetail {
        self.refreshMovieDiscs()
        await self.apiService.sessionScope.playbackCoordinator.loadDiscHints(for: self.detail)
        if !Task.isCancelled { self.refreshMovieDiscs() }
      } else if self.favoriteTarget == nil, let child = self.favoriteCardChild {
        let parent = await self.apiService.sessionScope.favorites.favoriteSeries(for: self.detail, source: .lookup(child: child))
        guard !Task.isCancelled, !self.isPopped, self.favoriteCardChild?.requestID == child.requestID else { return }
        self.libraryFavorite = .known(parent)
      }
      // 被取代的查询已取消，不能清掉新查询的句柄。
      guard !Task.isCancelled else { return }
      self.mediaServerExistsTask = nil
    }
    // 同一首屏的来源映射和补查共用 3 秒，先有结果时也不重新计时。
    guard awaitsMovieLibrary, !hasSettledMovieButton, movieLibraryDeadline == nil else { return }
    movieLibraryDeadline = Task { [weak self] in
      guard (try? await Task.sleep(for: Self.movieLibraryWait)) != nil else { return }
      self?.endMovieLibraryWait()
    }
  }

  // MARK: - 电影的订阅与洗版

  /// 没订阅的电影还不知道有没有入库，头部订阅按钮继续转圈。
  var awaitsMovieLibrary: Bool { detail.type == "电影" && movieLibrary == .checking }

  /// 头部订阅按钮写「洗版」：电影已经入库，普通订阅会被 MoviePilot 直接判定完成，什么都不下载。
  var offersMovieUpgrade: Bool { detail.type == "电影" && movieLibrary == .present }

  /// 按钮停转时调用。
  func settleMovieButton() {
    if movieLibrary != .checking { endMovieLibraryWait() }
  }

  private func endMovieLibraryWait() {
    guard !isPopped else { return }
    hasSettledMovieButton = true
    movieLibraryDeadline?.cancel()
    movieLibraryDeadline = nil
    if awaitsMovieLibrary { movieLibrary = .absent }
  }

  private func setMovieLibraryPresence(_ present: Bool) {
    guard detail.type == "电影" else { return }
    let state: MovieLibraryState = present ? .present : .absent
    if movieLibrary != state { movieLibrary = state }
  }

  private func recordMovieLibraryItem(_ item: MediaServerItemRef?) {
    guard detail.type == "电影" else { return }
    if let item, !rejectedMovieItems.contains(movieItemIdentity(item)) {
      movieLibraryItem = item
    } else {
      movieLibraryItem = confirmedMovieCard
    }
    setMovieLibraryPresence(movieLibraryItem != nil)
  }

  private func confirmMovieFromProgress(_ item: MediaServerItemRef?, loadID: UUID) {
    guard detail.type == "电影", loadID != supersededMovieProgressID else { return }
    if let item {
      rejectedMovieItems.remove(movieItemIdentity(item))
      movieLibraryItem = item
    }
    setMovieLibraryPresence(true)
  }

  private func movieItemIdentity(_ item: MediaServerItemRef) -> MediaServerItemRef {
    guard let catalog = apiService.sessionScope.playbackCoordinator.favoriteCatalog else { return item }
    return item.bound(in: catalog)
  }

  /// 每份已核实失效的副本都要记住，补查期间不切换按钮。
  private func rejectMovieLibraryItem(_ item: MediaServerItemRef) {
    if let query = detailStatusQuery {
      apiService.sessionScope.playbackCoordinator.discardLibraryID(item, for: query)
    }
    rejectedMovieItems.insert(movieItemIdentity(item))
  }

  /// 只撤回仍指向失效副本的入库结论，保留其他副本或更新的查库结果。
  private func withdrawRejectedMovieItem() {
    guard let current = movieLibraryItem, rejectedMovieItems.contains(movieItemIdentity(current)) else { return }
    recordMovieLibraryItem(nil)
  }

  /// 回到前台时，未入库的电影可能刚下载完。用一次完整核对补齐播放、收藏和洗版。
  func refreshMovieLibraryOnActivation() {
    guard libraryPageActive, !isPopped, hasAppliedFullDetail, detail.type == "电影" else { return }
    if movieLibraryItem == nil, inAppPlaybackTarget == nil, libraryItemHint == nil, libraryJumpSnapshot == nil,
      apiService.playbackAvailability.offers(mediaType: detail.type) {
      startMediaServerExistsCheck()
    } else {
      refreshMovieLibraryForSubscription()
    }
  }

  /// 静默刷新只更新洗版，单次查空不打断已有播放和进度读取。
  @discardableResult
  func refreshMovieLibraryForSubscription() -> Task<Void, Never>? {
    guard !isPopped, hasAppliedFullDetail, detail.type == "电影", let identity = detail.identity,
      apiService.accessPolicy.canSubscribe(to: "电影"), apiService.accessPolicy.canCheckLibraryExists else { return nil }
    movieLibraryRefresh?.cancel()
    let snapshot = apiService.sessionSnapshot()
    let pending = mediaServerExistsTask
    movieLibraryRefresh = Task { [weak self] in
      await pending?.value
      guard let self, !Task.isCancelled else { return }
      defer { if !Task.isCancelled { self.movieLibraryRefresh = nil } }
      do {
        try self.apiService.validateSessionSnapshot(snapshot)
        guard self.detail.identity == identity else { return }
        let result = try await self.lookupLibraryItem(.subscription, offersPlayback: false, snapshot: snapshot)
        try self.apiService.validateSessionSnapshot(snapshot)
        guard self.detail.identity == identity, self.apiService.accessPolicy.canSubscribe(to: "电影"),
          self.apiService.accessPolicy.canCheckLibraryExists else { return }
        self.supersededMovieProgressID = self.seriesProgressLoadID
        self.recordMovieLibraryItem(result.item)
      } catch is CancellationError {
        return
      } catch {
        Logger.error("刷新电影入库状态失败: \(error)")
      }
    }
    return movieLibraryRefresh
  }

  /// 首页卡片已按条目自带编号确认过是这部作品，它就在媒体库里。MoviePilot 可能还没同步到，查询说没有也不算。
  private var confirmedMovieCard: MediaServerItemRef? {
    guard detail.type == "电影", let snapshot = libraryJumpSnapshot, snapshot.isConfirmedByNavigation,
      routeMedia.tmdb_id == detail.tmdb_id, routeMedia.type == detail.type,
      !rejectedMovieItems.contains(movieItemIdentity(snapshot.itemRef)) else { return nil }
    if let cardDestination, let catalog = apiService.sessionScope.playbackCoordinator.favoriteCatalog,
      catalog.server(named: snapshot.server)?.destination != cardDestination { return nil }
    return snapshot.itemRef
  }

  /// 应用内播放关着时，能订阅的电影仍要查一次，按钮才知道写「订阅」还是「洗版」。
  private var needsMovieLibrary: Bool {
    detail.type == "电影" && confirmedMovieCard == nil
      && apiService.accessPolicy.canSubscribe(to: "电影")
      && apiService.accessPolicy.canCheckLibraryExists
  }

  // MARK: - 豆瓣短评 / 影评

  /// 短评与影评共用的分页器：后端是偏移分页，`start` 取此前各批实际返回的条数（去重前）。
  ///
  /// 与 Web 的 `start = 已加载条数` 一致。不按「页码 × 每页条数」推算：豆瓣某批返回不足
  /// 每页条数时会跳过条目或提前判到底。也不按去重后的条数推算：去重丢掉的条目仍占用服务端
  /// 的位置，按去重后条数推算会让下一批与上一批重叠。豆瓣条目在进入详情页后解析（见
  /// `loadDoubanDiscussionIfNeeded`），解析没完成或随详情重置时按「取消」处理，不会用失效的条目发请求；
  /// 后端版本在每次请求前重新求值，设置掉回门槛下后不再继续分页。
  private static func makeDoubanDiscussionPaginator(
    kind: DoubanDiscussionEntry.Kind,
    sourceBox: DoubanSourceBox,
    apiService: APIService
  ) -> Paginator<DoubanDiscussionEntry> {
    var seenKeys = Set<String>()
    return Paginator<DoubanDiscussionEntry>(
      apiService: apiService,
      threshold: DoubanDiscussionAvailability.loadMoreThreshold,
      // 豆瓣返回 total：分页器据此判到底，不再多发一次空请求；胶囊数量也读它。
      cursorFetcher: { @MainActor [apiService, sourceBox] cursor in
        // 入口条件中途失效（后端版本掉回门槛下）时按「取消」处理：不能返回空数组，否则会被当成
        // 确认为空的终页；解析没完成或随详情重置时同样按取消处理。
        // 结果来自来源条目时不受短评开关影响；只有反向识别（IMDb / 名称识别）才看开关。
        guard
          DoubanDiscussionAvailability.supports(
            backendVersion: apiService.backendVersion),
          let source = sourceBox.value,
          source.origin == .route || apiService.accountData.bool(for: .doubanComments)
        else { throw CancellationError() }
        let pageSize = DoubanDiscussionAvailability.pageSize
        let start = cursor.offset
        switch kind {
        case .comment:
          let page = try await apiService.fetchDoubanComments(
            doubanId: source.doubanID, typeName: source.mediaType, start: start, count: pageSize)
          return PaginatedBatch(
            items: page.resolvedItems.map(DoubanDiscussionEntry.init(comment:)), total: page.total)
        case .review:
          let page = try await apiService.fetchDoubanReviews(
            doubanId: source.doubanID, typeName: source.mediaType, start: start, count: pageSize)
          return PaginatedBatch(
            items: page.resolvedItems.map(DoubanDiscussionEntry.init(review:)), total: page.total)
        }
      },
      processor: { @MainActor items, newItems in
        let unique = newItems.filter { seenKeys.insert($0.id).inserted }
        guard !unique.isEmpty else { return false }
        items.append(contentsOf: unique)
        return true
      },
      onReset: { @MainActor in
        seenKeys.removeAll()
      }
    )
  }

  /// 豆瓣推荐的货架：按固定下来的豆瓣条目取推荐，接口是页码分页
  /// （`douban/recommend/{id}/{type}?page=`）。条目来自来源时不受推荐开关影响；
  /// 来自反向识别时看推荐开关。切季不换条目，翻页继续请求第一次固定下来的那个条目。
  private static func makeDoubanRecommendPaginator(
    sourceBox: DoubanSourceBox,
    pinnedSourceBox: PinnedDoubanSourceBox,
    apiService: APIService
  ) -> Paginator<MediaInfo> {
    var seenKeys = Set<String>()
    return Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService, sourceBox, pinnedSourceBox] page in
        // 入口条件中途失效（后端版本掉回门槛下）时按「取消」处理，和短评/影评分页器一致。
        guard
          DoubanDiscussionAvailability.supports(
            backendVersion: apiService.backendVersion)
        else { throw CancellationError() }
        // 设置关掉按「取消」处理：返回空数组会被分页器当成成功到达终页。
        // 固定条目来自来源时不看开关；来自反向识别时才看推荐开关。
        if pinnedSourceBox.value == nil { pinnedSourceBox.value = sourceBox.value }
        guard let source = pinnedSourceBox.value,
          source.origin == .route || apiService.accountData.bool(for: .doubanRecommendations)
        else { throw CancellationError() }
        return try await apiService.fetchDoubanRecommendations(
          doubanID: source.doubanID, typeName: source.mediaType, page: page)
      },
      processor: { @MainActor items, newItems in
        let unique = MediaInfo.deduplicate(newItems, existingKeys: &seenKeys)
        guard !unique.isEmpty else { return false }
        items.append(contentsOf: unique)
        return true
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap { $0 }
      },
      onReset: { @MainActor in
        seenKeys.removeAll()
        pinnedSourceBox.value = nil
      },
      onPageLoaded: apiService.accountData.relatedMediaCollector()
    )
  }

  /// 来源推荐（Bangumi / AniList）：按导航来源条目取推荐，不参与预载、不随季切换。
  private static func makeSourceRecommendPaginator(
    routeOriginBox: RouteOriginBox,
    apiService: APIService
  ) -> Paginator<MediaInfo> {
    var seenKeys = Set<String>()
    return Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService, routeOriginBox] page in
        guard let origin = routeOriginBox.value,
          origin.source == "bangumi" || origin.source == "anilist"
        else { throw CancellationError() }
        return try await apiService.fetchSourceRecommendations(
          source: origin.source, mediaID: origin.mediaID, page: page)
      },
      processor: { @MainActor items, newItems in
        let unique = MediaInfo.deduplicate(newItems, existingKeys: &seenKeys)
        guard !unique.isEmpty else { return false }
        items.append(contentsOf: unique)
        return true
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap { $0 }
      },
      onReset: { @MainActor in
        seenKeys.removeAll()
      },
      onPageLoaded: apiService.accountData.relatedMediaCollector()
    )
  }

  /// 胶囊文字，例如「短评 128」；规则见 `DoubanDiscussionAvailability.chipTitle`。
  /// 多季剧集前面加季号（「第2季 短评 128」），让用户知道这些评论属于哪一季。
  func doubanChipTitle(for kind: DoubanDiscussionEntry.Kind) -> String {
    let title = DoubanDiscussionAvailability.chipTitle(
      for: kind,
      total: doubanPaginator(for: kind).total,
      loadedCount: doubanPaginator(for: kind).items.count
    )
    guard let prefix = doubanSeasonPrefix else { return title }
    return "\(prefix) \(title)"
  }

  /// 短评/影评胶囊前的季号：只有能确认是多季时加，单季剧集不重复季号。
  /// 季号取「当前内容所属的豆瓣条目」，换季重解析期间沿用上一条目，避免新季号贴到旧季评论上。
  private var doubanSeasonPrefix: String? {
    guard hasMultipleSeasons,
      let season = (doubanSourceBox.value ?? lastResolvedDoubanSource)?.season
    else { return nil }
    // 特别篇（第 0 季）与全 App 其他位置一致显示「特别篇」；负季号等非法值不显示。
    return DoubanDiscussionAvailability.seasonPrefix(season)
  }

  /// 详情里可用于核对豆瓣候选的片名：原名、译名和别名。豆瓣搜索是包含匹配，必须逐个比对。
  private static func discussionAliases(_ detail: MediaInfo) -> [String] {
    var seen = Set<String>()
    var aliases: [String] = []
    for raw in [detail.title, detail.original_title, detail.original_name] + (detail.names ?? []) {
      guard let value = DoubanDiscussionIdentity.normalized(raw) else { continue }
      guard seen.insert(value.lowercased()).inserted else { continue }
      aliases.append(value)
    }
    return aliases
  }

  /// 这一页能不能确认是多季：详情自带的季数、季详情、剧目录和分季数据任一处大于 1 就算。
  private var hasMultipleSeasons: Bool {
    let counts = [
      detail.reportedSeasonCount ?? 0,
      detail.season_info?.count ?? 0,
      episodeSeasons?.count ?? 0,
      preloadTask?.seasonViewModel?.seasonInfos.count ?? 0,
    ]
    return (counts.max() ?? 0) > 1
  }

  func doubanPaginator(for kind: DoubanDiscussionEntry.Kind) -> Paginator<DoubanDiscussionEntry> {
    switch kind {
    case .comment: return doubanCommentsPaginator
    case .review: return doubanReviewsPaginator
    }
  }

  func doubanRowState(for kind: DoubanDiscussionEntry.Kind) -> DoubanDiscussionRowState {
    // 页面已离场：停在退场前那一帧，不把取消分页当成失败。
    if let frozen = frozenDoubanRows[kind] { return frozen.state }
    // 重新解析期间（例如点失败卡上的重试）还没有条目：显示加载卡，区块和焦点都不消失。
    if isResolvingDoubanSource, doubanSourceBox.value == nil { return .loading }
    // 没有豆瓣条目时说明原因，不整块消失：只有网络或接口出错才给重试，没找到对应条目时重试也没用。
    switch missingDoubanSourceReason {
    case .notFound: return .unmatched
    case .failed: return .failed
    case nil: break
    }
    let paginator = doubanPaginator(for: kind)
    return DoubanDiscussionAvailability.rowState(
      hasRequested: requestedDoubanKinds.contains(kind),
      itemCount: paginator.items.count,
      isLoadingFirstPage: paginator.isFirstLoading,
      hasError: paginator.hasError,
      hasMore: paginator.hasMore
    )
  }

  /// 豆瓣行尾部是否在加载下一页；出栈后返回冻结值，退场时尾部的加载指示不会消失。
  func doubanIsLoadingMore(for kind: DoubanDiscussionEntry.Kind) -> Bool {
    if let frozen = frozenDoubanRows[kind] { return frozen.isLoadingMore }
    return doubanPaginator(for: kind).isLoadingMore
  }

  /// 豆瓣行尾部是否加载失败；出栈后返回冻结值，退场时重试入口不会被撤掉。
  func doubanHasError(for kind: DoubanDiscussionEntry.Kind) -> Bool {
    if let frozen = frozenDoubanRows[kind] { return frozen.hasError }
    return doubanPaginator(for: kind).hasError
  }

  /// 货架行尾状态：出栈后返回冻结值，退场时尾部的加载指示和重试入口都不会被撤掉。
  func shelfTail<Item: Identifiable>(for paginator: Paginator<Item>) -> DetailShelfTail {
    frozenShelfTails[paginator.listID] ?? Self.liveShelfTail(for: paginator)
  }

  /// 货架行尾的「重试」：只在失败状态下生效；出栈后不再发请求。
  @discardableResult
  func retryShelf<Item: Identifiable>(_ paginator: Paginator<Item>) -> Task<Void, Never>? {
    guard !isPopped else { return nil }
    return paginator.startRetryAfterError()
  }

  private static func liveShelfTail<Item: Identifiable>(
    for paginator: Paginator<Item>
  ) -> DetailShelfTail {
    .resolve(isLoadingMore: paginator.isLoadingMore, hasError: paginator.hasError)
  }

  /// 区块是否可见（不含入口条件；入口条件由视图结合当前设置判断）。
  var isDoubanDiscussionSectionVisible: Bool {
    DoubanDiscussionAvailability.isSectionVisible(
      comments: doubanRowState(for: .comment),
      reviews: doubanRowState(for: .review)
    )
  }

  /// 进入详情页后解析豆瓣条目，再拉短评第一页；影评等用户切过去再拉（与 Web 一致，避免同时请求两个豆瓣接口）。
  ///
  /// - 不参与首屏预载、不阻塞 `isFirstRowReady`，区块异步渐进显示。
  /// - 完整详情应用之前不发请求：入口卡片带来的部分详情里的豆瓣 ID / IMDb 编号 / 类型可能与完整详情不同。
  /// - 后端版本或媒体类型不满足时**不发请求**，也不做 IMDb 编号搜索和名称识别。
  /// - 豆瓣条目按「详情自带 → IMDb 编号搜索 → 名称识别」解析，解析完成才开始拉评论；解析不到显示说明。
  /// - 条件在调用时重新求值，「设置晚到」时后续调用仍能补发；发起后不再重发。
  /// - 调用方负责 `allowsRequests` 门禁：启动会话准备期间不得调用。
  func loadDoubanDiscussionIfNeeded() {
    // 页面已离场：退场里不再发起或重启解析，按钮停在最后一帧。
    guard !isPopped else { return }
    guard hasAppliedFullDetail else { return }
    // 版本晚到时也在这里补一次来源季确认；能力未就绪不会标记为已请求。
    // 只走这个入口（视图在 allowsRequests 下调用），不订阅设置变化，后台页面不能被通知拉起请求。
    confirmRouteSeasonIfNeeded()
    guard canResolveDoubanSources else { return }
    // 电视剧还不知道看的是哪一季时先不解析：豆瓣按季分条目，没有季号的外部查询分不出第一季和第二季。
    // 剧集行挂载后会把实际季报上来（`doubanSeasonDidChange`），由它触发解析；
    // 详情自带且可直接使用的豆瓣条目可以先加载。
    if isWaitingForEpisodeSeason { return }
    if doubanSourceBox.value != nil {
      let currentSeason = pageSeason()
      // 换季时开关关着、之后才打开：上次有结论的季和当前季不一致就补一次。
      // 和「最近一次有结论的季」比，不是和条目自带的季比：新季查不到时会保留上一季的条目，
      // 按条目的季比会每次都重新识别一遍；被取消的在途请求不算结论，重新打开开关后仍会重试。
      let seasonChanged =
        MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil
        && lastResolutionSeason != currentSeason
      if seasonChanged, canStartDoubanResolution(season: currentSeason) {
        startDoubanDiscussionResolution()
        return
      }
      // 新季不能替换当前来源内容（例如来源短评还在显示）时，仍给原条目的推荐一次重试机会。
      // 按当前展示的分类补齐，而不是固定只拉短评：重开开关时用户可能正停在「影评」，
      // 只发短评会让影评留在 idle，视图一直显示「正在加载影评…」且没有重试入口。
      startDoubanDiscussionIfNeeded(doubanDiscussionKind)
      startDoubanRecommendIfNeeded()
      // 这一季查空或出错、页面展示的是别处的条目（沿用上一季，或详情给的是不分季兜底条目）：
      // 有效查空只复查本地映射；出错、查空已过期或这一季现在有了来源则重新解析。
      // 不按展示条目的季号判断：豆瓣详情页的剧集没有选中季、条目却标着第 1 季，每次重入都会清空评论重拉。
      // 重新解析仍经过 `startDoubanDiscussionResolution` 里的 `canStartDoubanResolution`，不会绕过来源内容保护。
      if missingDoubanSeasons[currentSeason] != nil || lastResolutionFailed {
        if hasCurrentDoubanSource(season: currentSeason)
          || !hasConcludedMissingDoubanSource(for: currentSeason)
        {
          startDoubanDiscussionResolution()
        } else {
          recheckConfirmedDoubanMappingIfNeeded(season: currentSeason)
        }
      }
      return
    }
    // 这一季已经确认没有豆瓣条目，且现在也没有新的可用来源：每次返回页面不重跑识别
    // （失败仍可重试，见下方）。补全后的详情带来了豆瓣 ID 时，上面的来源判断会把它放行。
    let season = pageSeason()
    if hasConcludedMissingDoubanSource(for: season), !hasCurrentDoubanSource(season: season) {
      // 别的入口可能刚确认了 TMDB → 豆瓣映射：重入时读一次本地确认关系，命中就重新解析；
      // 没命中保持原样，不翻 loading 状态（Hero 按钮不闪）。
      recheckConfirmedDoubanMappingIfNeeded(season: season)
      return
    }
    startDoubanDiscussionResolution()
  }

  /// 电视剧还不知道看的是哪一季、也没有详情自带的条目：等剧集行把季报上来才能解析。
  private var isWaitingForEpisodeSeason: Bool {
    DoubanDiscussionAvailability.normalizedMediaType(detail.type) == "电视剧"
      && pageSeason() == nil
      && detailDoubanResolution(mediaType: "电视剧", season: nil) == nil
  }

  /// 普通 TMDB 剧集详情提供的条目。剧集行尚未选季时可以展示它已有的评论。
  private var episodeDetailDoubanSource: DoubanDiscussionResolution? {
    guard !hasDoubanRouteSource, MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil,
      let doubanID = DoubanDiscussionAvailability.normalizedDoubanID(detail.douban_id)
    else { return nil }
    return DoubanDiscussionResolution(
      doubanID: doubanID, mediaType: "电视剧", season: MediaIdentifier.validSeason(detail.season),
      origin: .detail)
  }

  /// 这一页有可用的豆瓣来源：来源信息有效，且来源站点是豆瓣。
  private var hasDoubanRouteSource: Bool {
    tmdbRouteOrigin?.source == "douban"
  }

  /// 这一页允许反向识别（IMDb 直查 / 名称识别）：
  /// 有豆瓣来源的页面看短评开关；普通 TMDB 页两个开关有一个开着就行。
  private var allowsDoubanReverseRecognition: Bool {
    if hasDoubanRouteSource {
      return apiService.accountData.bool(for: .doubanComments)
    }
    return apiService.accountData.bool(for: .doubanComments)
      || apiService.accountData.bool(for: .doubanRecommendations)
  }

  /// 当前解析结果是否来自来源条目（直接显示，不看豆瓣开关）。
  private var isCurrentDoubanFromRoute: Bool {
    (doubanSourceBox.value ?? lastResolvedDoubanSource)?.origin == .route
  }

  /// 是否还值得解析豆瓣条目：评论与推荐至少打开一个，或这一页本身带着豆瓣来源；
  /// 后端版本、媒体类型满足，且这一页本来就该有豆瓣内容（TMDB 详情页，或详情自带豆瓣条目的页面）。
  private var canResolveDoubanSources: Bool {
    canLoadDoubanDiscussion
      && supportsDoubanContent
      && (hasDoubanRouteSource || apiService.accountData.bool(for: .doubanComments)
        || apiService.accountData.bool(for: .doubanRecommendations))
  }

  /// 豆瓣内容只出现在 TMDB 详情页和详情自带豆瓣条目的页面；其他来源的详情页保持原样。
  private var supportsDoubanContent: Bool {
    isTMDBDetailPage || DoubanDiscussionAvailability.normalizedDoubanID(detail.douban_id) != nil
  }

  /// 评论区块是否显示：条目已解析，或要说明为什么没有。结果来自来源时不受开关影响；
  /// 来自反向识别时看短评/影评开关。
  var hasDoubanComments: Bool {
    guard hasDoubanDiscussionSource || (missingDoubanSourceReason != nil && doubanCommentsPaginator.items.isEmpty)
    else { return false }
    return isCurrentDoubanFromRoute || apiService.accountData.bool(for: .doubanComments)
  }

  /// 豆瓣推荐行是否显示：固定条目来自来源时不看开关，来自反向识别时看推荐开关。
  var hasDoubanRecommendations: Bool {
    guard hasDoubanRecommendationsSource, isTMDBDetailPage,
      let pinned = pinnedDoubanSourceBox.value
    else { return false }
    return pinned.origin == .route || apiService.accountData.bool(for: .doubanRecommendations)
  }

  /// 来源推荐行（Bangumi / AniList）：只随导航来源出现，不按季切换、不受豆瓣开关控制。
  var sourceRecommendationsShelfTitle: String? {
    switch tmdbRouteOrigin?.source {
    case "bangumi": return "Bangumi推荐"
    case "anilist": return "AniList推荐"
    default: return nil
    }
  }

  var hasSourceRecommendations: Bool {
    sourceRecommendationsShelfTitle != nil && hasSourceRecommendationsSource && isTMDBDetailPage
  }

  /// Hero 上打开来源条目的按钮文字；只有 Bangumi / AniList 有，豆瓣走现有的「豆瓣」按钮。
  var sourceJumpButtonTitle: String? {
    switch tmdbRouteOrigin?.source {
    case "bangumi": return "Bangumi"
    case "anilist": return "AniList"
    default: return nil
    }
  }

  /// Hero 来源按钮的目标：始终指向来源条目本身，不随当前季切换。
  var sourceJumpTarget: MediaInfo? {
    guard isTMDBDetailPage, let origin = tmdbRouteOrigin,
      let mediaID = MediaIdentifier.positiveNumericSourceIdentifier(origin.mediaID),
      let numericID = Int(mediaID)
    else { return nil }
    let type = origin.displaySourceType
    switch origin.source {
    case "bangumi":
      return MediaInfo(
        bangumi_id: numericID,
        source: "bangumi",
        media_id: mediaID,
        title: detail.title,
        original_title: detail.original_title,
        type: type,
        year: detail.year,
        poster_path: nil,
        backdrop_path: nil,
        overview: detail.overview,
        vote_average: detail.vote_average
      )
    case "anilist":
      return MediaInfo(
        anilist_id: numericID,
        source: "anilist",
        media_id: mediaID,
        title: detail.title,
        original_title: detail.original_title,
        type: type,
        year: detail.year,
        poster_path: nil,
        backdrop_path: nil,
        overview: detail.overview,
        vote_average: detail.vote_average
      )
    default:
      return nil
    }
  }

  /// 是否是 TMDB 详情页（从「TMDB详情页」入口进来的页面）。
  /// 豆瓣推荐行、豆瓣跳转按钮和「TMDB推荐」标题只在这种页面加；其他来源的详情页保持原样。
  /// 入口条目解析出的来源（详情请求用的也是它）：完整详情没带 `source` 时，详情页元数据行用它标来源。
  /// 只有 `mediaid_prefix` 的插件条目也能拿到来源。
  var routeSource: String? { routeMedia.identity?.source }

  private var isTMDBDetailPage: Bool {
    MediaIdentifier.normalizeSource(detail.source) == "themoviedb"
  }

  /// 「推荐」行标题：TMDB 详情页标明来源，其他来源的详情页保持「推荐」不变。
  var recommendationsShelfTitle: String {
    isTMDBDetailPage ? "TMDB推荐" : "推荐"
  }

  /// Hero「豆瓣」按钮的显示状态。
  nonisolated enum DoubanJumpButtonState: Equatable {
    /// 不显示：不是 TMDB 详情页、后端版本不支持、媒体类型不支持，或两个豆瓣开关都关了。
    case hidden
    /// 还没有可跳转的条目，但第一次解析还没开始（完整详情没到、等会话或剧集行报季号），或正在解析：灰着、转圈、不能聚焦。
    case pending
    /// 解析过但没有结果（含被取消、例如同账号重登作废），或解析不会开始（详情加载失败、剧集行报不出季号）：
    /// 灰着、不能聚焦，不再转圈。被取消的解析等页面下次激活时重试，那时重新转圈。
    case unavailable
    /// 有可跳转的条目：可点。换季重新解析期间继续指向上一个条目，保持可点。
    case ready
  }

  var doubanJumpButtonState: DoubanJumpButtonState {
    guard isTMDBDetailPage else { return .hidden }
    // 从豆瓣卡片进来的页面：按钮固定指向卡片条目，只要来源信息有效就可点，
    // 不看豆瓣开关、不看当前季，也不等解析结果。
    if hasDoubanRouteSource, let origin = tmdbRouteOrigin,
      origin.doubanMediaType != nil
    {
      return .ready
    }
    guard DoubanDiscussionAvailability.canLoad(
        mediaType: detail.type, backendVersion: apiService.backendVersion),
      apiService.accountData.bool(for: .doubanComments)
        || apiService.accountData.bool(for: .doubanRecommendations)
    else { return .hidden }
    // 普通 TMDB 页：固定指向第一次识别成功的条目，之后切季不换。
    if fixedDoubanJumpSource != nil { return .ready }
    if isResolvingDoubanSource { return .pending }
    // 进页面就转圈，不先灰着再转：第一次解析开始前，只要之后会开始，就按加载中显示。
    return willStartDoubanResolution ? .pending : .unavailable
  }

  /// 第一次解析还没开始，且之后会开始：用于豆瓣按钮在解析开始前就显示加载中。
  /// 已经开始过（不论结果，包括被取消）或解析不会开始（详情加载失败、这一季不能解析、剧集行报不出季号）时返回 false，
  /// 按钮不会一直转。
  private var willStartDoubanResolution: Bool {
    guard !hasStartedDoubanResolution else { return false }
    if preloadTask?.isDetailFailed == true { return false }
    // 完整详情应用后才开始解析，在此之前按会开始处理。
    guard hasAppliedFullDetail else { return true }
    guard canStartDoubanResolution(season: pageSeason()) else { return false }
    if isWaitingForEpisodeSeason {
      // 剧集行只在有 TMDB 编号时挂载；没有剧集行、或当前 TMDB 编号的剧集行报不出季号，就等不到季号。
      guard let tmdbID = MediaDetailEpisodeSeasons.tmdbID(for: detail) else { return false }
      return episodeRowCannotReportSeasonTMDBID != tmdbID
    }
    return true
  }

  /// 剧集行能不能报出默认顺序的季号：报不出时记下对应的 TMDB 编号，豆瓣按钮不再等季号；
  /// 切回默认顺序或季目录读到后恢复。忽略旧剧集行实例迟到的回调。
  func episodeRowCannotReportSeasonDidChange(_ cannotReport: Bool, tmdbID: Int? = nil) {
    guard let currentTMDBID = MediaDetailEpisodeSeasons.tmdbID(for: detail) else {
      if episodeRowCannotReportSeasonTMDBID != nil {
        episodeRowCannotReportSeasonTMDBID = nil
      }
      return
    }
    let reportedTMDBID = tmdbID ?? currentTMDBID
    guard reportedTMDBID == currentTMDBID else { return }
    let next: Int? = cannotReport ? currentTMDBID : nil
    guard episodeRowCannotReportSeasonTMDBID != next else { return }
    episodeRowCannotReportSeasonTMDBID = next
  }

  /// 头部「豆瓣」跳转按钮的目标。
  ///
  /// 从豆瓣卡片进来的页面固定指向卡片条目；普通 TMDB 页固定指向第一次识别成功的条目，
  /// 不随季切换，也不复用豆瓣推荐锁定的条目（那个只在推荐开关开着时写入）。
  var doubanJumpTarget: MediaInfo? {
    guard isTMDBDetailPage else { return nil }
    if hasDoubanRouteSource, let origin = tmdbRouteOrigin,
      let mediaType = origin.doubanMediaType
    {
      return doubanJumpMediaInfo(doubanID: origin.mediaID, mediaType: mediaType)
    }
    guard apiService.accountData.bool(for: .doubanComments)
      || apiService.accountData.bool(for: .doubanRecommendations),
      let source = fixedDoubanJumpSource
    else { return nil }
    return doubanJumpMediaInfo(doubanID: source.doubanID, mediaType: source.mediaType)
  }

  private func doubanJumpMediaInfo(doubanID: String, mediaType: String) -> MediaInfo {
    MediaInfo(
      douban_id: doubanID,
      source: "douban",
      media_id: doubanID,
      title: detail.title,
      original_title: detail.original_title,
      type: mediaType,
      year: detail.year,
      poster_path: nil,
      backdrop_path: nil,
      overview: detail.overview,
      vote_average: detail.vote_average
    )
  }

  /// 区块入口：后端版本支持评论接口、媒体类型能解析。真正显示还要看能不能解析出豆瓣条目。
  var canLoadDoubanDiscussion: Bool {
    DoubanDiscussionAvailability.canLoad(
      mediaType: detail.type,
      backendVersion: apiService.backendVersion
    )
  }

  /// 用户点了分类胶囊。点当前已选中的分类不算改选，短评为空时仍会自动改看影评。
  func selectDoubanDiscussion(_ kind: DoubanDiscussionEntry.Kind) {
    guard kind != doubanDiscussionKind else { return }
    hasUserChosenDoubanKind = true
    doubanDiscussionKind = kind
    startDoubanDiscussionIfNeeded(kind)
  }

  /// 状态卡后面的「重试」按钮：只重试当前分类。豆瓣条目还没解析出来时改成重新解析。
  func retryDoubanDiscussion() {
    guard hasAppliedFullDetail, canLoadDoubanDiscussion else { return }
    guard doubanSourceBox.value != nil else {
      // 失败标记留到这次解析有结论再清：清了区块会立刻消失、焦点也会掉出去。
      startDoubanDiscussionResolution()
      return
    }
    let kind = doubanDiscussionKind
    requestedDoubanKinds.insert(kind)
    runDoubanDiscussionFirstPage(kind)
  }

  /// 已有内容、加载更多失败时行尾的「重试」按钮：只重试当前分类的下一批。
  func retryDoubanDiscussionNextPage() {
    guard !isPopped, hasAppliedFullDetail, canLoadDoubanDiscussion, doubanSourceBox.value != nil
    else { return }
    retryShelf(doubanPaginator(for: doubanDiscussionKind))
  }

  private func startDoubanDiscussionIfNeeded(_ kind: DoubanDiscussionEntry.Kind) {
    guard let source = doubanSourceBox.value,
      source.origin == .route || apiService.accountData.bool(for: .doubanComments),
      !requestedDoubanKinds.contains(kind)
    else { return }
    requestedDoubanKinds.insert(kind)
    runDoubanDiscussionFirstPage(kind)
  }

  /// 豆瓣推荐：固定条目来自来源时直接加载；来自反向识别时看推荐开关。
  /// 同一份详情只发起一次，重置后再来。
  private func startDoubanRecommendIfNeeded() {
    guard isTMDBDetailPage, let source = doubanSourceBox.value else { return }
    // 卡片条目优先：推荐此前锁定的是反查（或详情自带）的条目时，第一次用上来源条目就替换一次。
    // 替换后锁定的是来源条目，之后切季不再变。
    if source.origin == .route, let pinned = pinnedDoubanSourceBox.value, pinned.origin != .route {
      hasRequestedDoubanRecommendations = false
      hasDoubanRecommendationsSource = false
      pinnedDoubanSourceBox.value = nil
      doubanRecommendPaginator.clear()
    }
    guard !hasRequestedDoubanRecommendations else { return }
    let isRouteSource = source.origin == .route
    guard isRouteSource || apiService.accountData.bool(for: .doubanRecommendations) else {
      return
    }
    hasRequestedDoubanRecommendations = true
    hasDoubanRecommendationsSource = true
    let load = doubanRecommendPaginator.startRefresh()
    // startRefresh 会重置分页器（含固定条目）；固定条目在重置之后写入，翻页始终属于这一条。
    if pinnedDoubanSourceBox.value == nil {
      pinnedDoubanSourceBox.value = source
    }
    // 记下发这次请求时的分页代际：期间又换了一轮（切季、重试）时，旧回调的结论不适用。
    let token = doubanRecommendPaginator.listIdentity
    let finishBatch = apiService.accountData.beginDetailSuggestionBatch()
    Task { @MainActor [weak self] in
      defer { finishBatch?() }
      await load.value
      guard let self, !Task.isCancelled else { return }
      let paginator = self.doubanRecommendPaginator
      guard paginator.listIdentity == token else { return }
      // 有内容或确认没有内容都算完成；失败（hasError）和被取消（例如自动重登换了会话）都放开标记，
      // 空货架没有重试入口，下次页面触发时再试一次。
      guard paginator.items.isEmpty, paginator.hasError || paginator.hasMore else { return }
      self.hasRequestedDoubanRecommendations = false
      self.hasDoubanRecommendationsSource = false
      self.pinnedDoubanSourceBox.value = nil
    }
  }

  /// 取消在途解析并推进代际：旧任务即使还在跑，完成时也会被丢弃。
  /// `keepsDisplayState`：页面离场时用。转场中这一页还会再渲染
  /// `PresentationTransitionRetention.duration` 那么久，「豆瓣」按钮的转圈要停在最后一帧。
  private func cancelDoubanResolution(keepsDisplayState: Bool = false) {
    doubanResolutionTask?.cancel()
    doubanResolutionTask = nil
    doubanResolutionGeneration &+= 1
    guard !keepsDisplayState else { return }
    isResolvingDoubanSource = false
    resolvingSeason = nil
  }

  /// 设置页改了豆瓣开关：不能开始反向识别的页面上，在途的反向识别结果作废；
  /// 已经显示的来源内容保留，不清空。
  private func doubanPreferencesDidChange() {
    objectWillChange.send()
    guard doubanResolutionTask != nil, !allowsDoubanReverseRecognition else { return }
    // 来源季直用不发网络请求；这类在途任务即使开关关闭也应当完成，不能被设置通知取消。
    if let season = resolvingSeason ?? pageSeason(),
      routeDoubanResolution(season: season) != nil
    {
      return
    }
    cancelDoubanResolution()
  }

  /// 从来源条目直接得到的豆瓣解析结果；来源不能用于这一季时返回 nil。
  private func routeDoubanResolution(season: Int?) -> DoubanDiscussionResolution? {
    guard let origin = tmdbRouteOrigin, origin.source == "douban",
      origin.canUseSourceSeason(season),
      let mediaType = origin.doubanMediaType
    else { return nil }
    // 只有后端确认过的 TMDB 季才写进结果；未确认季时不在胶囊上标季号。
    return DoubanDiscussionResolution(
      doubanID: origin.mediaID,
      mediaType: mediaType,
      season: origin.tmdbSeason,
      origin: .route
    )
  }

  /// 切回来源能直接用的季：原地换回来源条目，不发任何识别请求。
  private func applyRouteDoubanResolution(
    _ resolution: DoubanDiscussionResolution, season: Int?
  ) {
    lastResolutionSeason = season
    resolvingSeason = nil
    missingDoubanSourceReason = nil
    missingDoubanSeasons.removeValue(forKey: season)
    hasDoubanDiscussionSource = true
    let isSameSource = doubanSourceBox.value == resolution
    doubanSourceBox.value = resolution
    lastResolvedDoubanSource = resolution
    // 同一个来源条目已经在显示（例如从别的季切回来）：评论仍是这一条，不要清空重拉。
    if isSameSource {
      startDoubanDiscussionIfNeeded(doubanDiscussionKind)
      startDoubanRecommendIfNeeded()
      return
    }
    // 上一季的短评和影评都不再属于当前条目：一起清空，重新拉来源季的第一页。
    requestedDoubanKinds.removeAll()
    doubanCommentsPaginator.clear()
    doubanReviewsPaginator.clear()
    startDoubanDiscussionIfNeeded(doubanDiscussionKind)
    // 豆瓣推荐固定第一次加载的条目；此前锁定的是反查条目时换成来源条目一次。
    startDoubanRecommendIfNeeded()
  }

  /// 完整详情应用后加载 Bangumi / AniList 推荐：只加载一次，不随季切换，也不参与预载。
  func loadSourceRecommendationsIfNeeded() {
    guard hasAppliedFullDetail, isTMDBDetailPage, let origin = tmdbRouteOrigin,
      origin.source == "bangumi" || origin.source == "anilist",
      !hasRequestedSourceRecommendations
    else { return }
    hasRequestedSourceRecommendations = true
    hasSourceRecommendationsSource = true
    let load = sourceRecommendPaginator.startRefresh()
    let token = sourceRecommendPaginator.listIdentity
    let finishBatch = apiService.accountData.beginDetailSuggestionBatch()
    Task { @MainActor [weak self] in
      defer { finishBatch?() }
      await load.value
      guard let self, !Task.isCancelled else { return }
      let paginator = self.sourceRecommendPaginator
      guard paginator.listIdentity == token else { return }
      // 失败或取消时放开标记，下次页面激活还能再试；确认没有内容时保持空行。
      guard paginator.items.isEmpty, paginator.hasError || paginator.hasMore else { return }
      self.hasRequestedSourceRecommendations = false
      self.hasSourceRecommendationsSource = false
    }
  }

  /// 解析豆瓣条目：详情自带 → IMDb 编号搜索 → 后端名称识别。成功后才拉评论第一页。
  /// 只在详情页进入后执行，预载链路不调用。
  private func startDoubanDiscussionResolution() {
    // 页面已离场：退场里不再起新的解析请求。
    guard !isPopped else { return }
    // 所有解析都经过这里：版本和开关在这里统一拦，映射复查等路径不用各自再查。
    guard doubanResolutionTask == nil, canResolveDoubanSources else { return }
    let season = pageSeason()
    // 首次加载、换季、重新激活、重试共用同一份准入判断。
    guard canStartDoubanResolution(season: season) else { return }
    doubanResolutionGeneration &+= 1
    let generation = doubanResolutionGeneration
    isResolvingDoubanSource = true
    hasStartedDoubanResolution = true
    let detail = detail
    // 第 2 季起用那一季的首播年做识别；取不到就不带年份。第一季和电影用整剧首播年。
    let seasonYear = season.flatMap { $0 >= 2 ? seasonAirYear($0) : nil }
    resolvingSeason = season
    let lookups = doubanLookups
    let snapshot = apiService.sessionSnapshot()
    doubanResolutionTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let outcome = await self.resolveDoubanDiscussion(
        detail: detail, season: season, seasonYear: seasonYear, lookups: lookups,
        snapshot: snapshot)
      guard !Task.isCancelled, self.doubanResolutionGeneration == generation else { return }
      self.doubanResolutionTask = nil
      self.isResolvingDoubanSource = false
      self.resolvingSeason = nil
      // 会话变了：这次结论属于别的会话，整轮作废（内容保持原样），也不再把转圈留着。
      guard self.apiService.isSessionUnchanged(from: snapshot) else { return }
      // 解析期间详情换过（重试、切条目）时丢弃旧结论，不把另一条媒体的评论挂到当前页。
      guard self.detail.identity == detail.identity else { return }
      switch outcome {
      case .stale:
        return
      case .resolved(let resolution):
        self.missingDoubanSeasons.removeValue(forKey: season)
        self.lastResolutionSeason = season
        self.applyResolvedDoubanDiscussion(resolution)
      case .notFound:
        self.lastResolutionSeason = season
        self.missingDoubanSourceReason = .notFound
        self.handleMissingDoubanResolution()
        // 结论属于「当前选中季」：只有页面上剩下的条目就是这一季自己的条目时才不记。
        // 详情给的未分季兜底条目、保留的上一季条目都不算这一季的专属条目，仍要记下来。
        let hasOwnSeasonSource = self.doubanSourceBox.value.map { $0.season == season } ?? false
        if !hasOwnSeasonSource {
          self.missingDoubanSeasons[season] = self.now()
        }
      case .failed:
        // 出错不是「确认没有」：下次进入页面仍可自动重试，不能记成无条目。
        self.missingDoubanSeasons.removeValue(forKey: season)
        self.lastResolutionSeason = season
        self.lastResolutionFailed = true
        self.missingDoubanSourceReason = .failed
        self.handleMissingDoubanResolution()
      }
    }
  }

  private func applyResolvedDoubanDiscussion(_ resolution: DoubanDiscussionResolution) {
    if fixedDoubanJumpSource == nil {
      fixedDoubanJumpSource = resolution
    }
    missingDoubanSourceReason = nil
    doubanSourceBox.value = resolution
    lastResolvedDoubanSource = resolution
    hasDoubanDiscussionSource = true
    // 季号、条数和卡片一起切换，按新条目重拉当前分类。
    requestedDoubanKinds.removeAll()
    doubanCommentsPaginator.clear()
    doubanReviewsPaginator.clear()
    startDoubanDiscussionIfNeeded(doubanDiscussionKind)
    // 豆瓣推荐保持首次加载的条目。
    startDoubanRecommendIfNeeded()
  }

  /// 解析没给出条目：详情自带的不分季条目对任何季都可用，优先于「沿用上一季」；
  /// 否则从别的季切回来会继续显示上一季的评论。没有兜底时才保留上一季，首次没解析到才显示状态卡。
  private func handleMissingDoubanResolution() {
    // 详情给的未分季条目季号为空，适用于当前任何一季；上次可能已经显示了别的季的条目。
    if lastResolutionSeason != 0, let fallback = episodeDetailDoubanSource, fallback.season == nil {
      // 已经是这个兜底时不重拉内容；仍按开关补一次加载，和下面的保留分支一致。
      if let current = doubanSourceBox.value, current.season == nil,
        current.doubanID == fallback.doubanID
      {
        missingDoubanSourceReason = nil
        startDoubanDiscussionIfNeeded(doubanDiscussionKind)
        startDoubanRecommendIfNeeded()
        return
      }
      applyResolvedDoubanDiscussion(fallback)
      return
    }
    guard doubanSourceBox.value == nil else {
      // 保留上一季的条目：这时也要补上评论/推荐加载（例如换季时短评开关是关的，
      // 解析查不到后回来，区块得能显示出来）。
      missingDoubanSourceReason = nil
      startDoubanDiscussionIfNeeded(doubanDiscussionKind)
      startDoubanRecommendIfNeeded()
      return
    }
    discardDoubanSourceAfterFailedResolution()
  }

  /// 解析没给出可用条目：停掉分页器和已经不对的旧条目。评论侧由状态卡说明原因，
  /// 旧的短评条目要清空，否则状态卡不会出现、还会留着上一季的内容。
  private func discardDoubanSourceAfterFailedResolution() {
    doubanSourceBox.value = nil
    lastResolvedDoubanSource = nil
    hasDoubanDiscussionSource = false
    hasDoubanRecommendationsSource = false
    hasRequestedDoubanRecommendations = false
    pinnedDoubanSourceBox.value = nil
    // 清空而不只是取消：条目已作废，旧推荐条目不能留在内存里被下一次页面读到。
    doubanRecommendPaginator.clear()
    requestedDoubanKinds.removeAll()
    // 短评和影评一起失效：否则当前分类是影评时，视图会继续渲染上一季的旧影评，也看不到状态卡。
    doubanCommentsPaginator.clear()
    doubanReviewsPaginator.clear()
  }

  /// 这一季是否还有有效的「确认没有豆瓣条目」结论。电影用 `nil` 季。
  /// 超过识别未命中缓存的有效期后按「没查过」处理，允许再查一次。
  private func hasConcludedMissingDoubanSource(for season: Int?) -> Bool {
    guard let concludedAt = missingDoubanSeasons[season] else { return false }
    return now().timeIntervalSince(concludedAt) < Self.missingDoubanSourceLifetime
  }

  /// 当前页这一季是否已经有可用的豆瓣来源（来源条目或详情自带）。
  /// 「确认没有」的结论只对当时的输入成立：详情后来补全了豆瓣 ID、或来源季晚到确认时，
  /// 这一季重新变成可解析，不能被旧结论挡住。
  private func hasCurrentDoubanSource(season: Int?) -> Bool {
    if routeDoubanResolution(season: season) != nil { return true }
    guard let mediaType = DoubanDiscussionAvailability.normalizedMediaType(detail.type) else {
      return false
    }
    return detailDoubanResolution(mediaType: mediaType, season: season) != nil
  }

  /// 已确认「没有条目」的季重入时，读一次本地已确认的 TMDB → 豆瓣映射。
  /// 映射可能在别的入口（豆瓣卡片 → TMDB、按需识别）刚被确认，不能继续用旧的空结论挡住评论。
  /// 没命中时保持原样且不进入 loading，Hero 按钮不会因为这次复查闪转圈。
  private func recheckConfirmedDoubanMappingIfNeeded(season: Int?) {
    guard !isPopped, apiService.supportsSharedMediaMapping, allowsDoubanReverseRecognition else {
      return
    }
    guard let tmdbType = Self.normalizedTMDBType(detail.type),
      let tmdbID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id)
    else { return }
    let tmdbSeason = tmdbType == "tv" ? season : nil
    if tmdbType == "tv", tmdbSeason == nil { return }
    let identity = detail.identity
    // 新目标取代旧目标：前一季的复查还没回来时，不能挡住当前季的复查。
    confirmedMappingRecheckTask?.cancel()
    confirmedMappingRecheckGeneration &+= 1
    let generation = confirmedMappingRecheckGeneration
    confirmedMappingRecheckTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        // 只有仍是当前这次复查时才清句柄；已被新目标替换时不能动新的任务。
        if self.confirmedMappingRecheckGeneration == generation {
          self.confirmedMappingRecheckTask = nil
        }
      }
      let source = await self.apiService.confirmedSource(
        source: "douban", tmdbType: tmdbType, tmdbID: tmdbID, tmdbSeason: tmdbSeason)
      // 复查期间页面可能换了媒体、换了季、又发起了新的复查或已出栈：结论只归当时的目标。
      guard !Task.isCancelled, source != nil, !self.isPopped,
        self.confirmedMappingRecheckGeneration == generation,
        self.detail.identity == identity, self.pageSeason() == season,
        self.hasConcludedMissingDoubanSource(for: season),
        !self.hasCurrentDoubanSource(season: season)
      else { return }
      self.startDoubanDiscussionResolution()
    }
  }

  /// 详情自带、未标季的豆瓣条目：对非特别篇的任何一季都能当兜底。
  private var unscopedDetailFallback: DoubanDiscussionResolution? {
    guard pageSeason() != 0, let fallback = episodeDetailDoubanSource, fallback.season == nil else {
      return nil
    }
    return fallback
  }

  /// 详情页当前显示的季：与剧集行默认选季同一规则（`initialSeason` 的来源）。
  /// 它决定 IMDb 反查是否可信（剧集只对应第一季），以及名称识别带哪一季。
  private func pageSeason() -> Int? {
    if hasSeasonOverride { return seasonOverride }
    return MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: routeMedia)
      ?? episodeDetailDoubanSource?.season
  }

  /// 这一季能否开始解析：来源条目可用、详情自带的本季豆瓣 ID 可用，或开关允许反向识别。
  /// 首次加载、换季和重新激活共用这一份判断。
  private func canStartDoubanResolution(season: Int?) -> Bool {
    if routeDoubanResolution(season: season) != nil { return true }
    guard let mediaType = DoubanDiscussionAvailability.normalizedMediaType(detail.type)
    else { return false }
    if detailDoubanResolution(mediaType: mediaType, season: season) != nil {
      return detailResolutionHasConsumer
    }
    return allowsDoubanReverseRecognition
  }

  /// 详情自带的豆瓣条目会覆盖当前内容：只有短评开关打开，或推荐开关打开且推荐还没请求过时才有消费者。
  /// 当前显示的是来源条目时，两个开关都关着的换季不应该把已经在屏幕上的来源内容换掉；
  /// 推荐首屏失败后需要重试时，也不能为了推荐把已经显示或正在加载的来源短评换掉。
  private var detailResolutionHasConsumer: Bool {
    guard isCurrentDoubanFromRoute else { return true }
    if apiService.accountData.bool(for: .doubanComments) { return true }
    return apiService.accountData.bool(for: .doubanRecommendations)
      && !hasRequestedDoubanRecommendations
      && !hasDisplayedRouteDoubanContent
  }

  /// 来源条目的评论区块是否还在屏幕上：加载中、有内容、失败可重试都算。
  /// 短评和影评都确认为空（区块已隐藏）时才放行推荐重试，不另写一套分页状态判断。
  private var hasDisplayedRouteDoubanContent: Bool {
    isCurrentDoubanFromRoute && isDoubanDiscussionSectionVisible
  }

  /// 剧集行换季后，按新季解析豆瓣短评和影评。
  ///
  /// - 剧集行刚加载时会把进入时的季报一遍；与正在解析的季相同就跳过，避免页面刚打开就白重置一次。
  func doubanSeasonDidChange(_ season: Int?, allowsRequests: Bool = true) {
    // 页面已离场：退场里迟到的季号不重起解析，也不把已保住的等待态取消掉。
    guard !isPopped else { return }
    guard hasAppliedFullDetail, MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil else { return }
    // 季还没算出来（切剧集组、季列表加载中）不算换季：等真实的季报上来再处理，
    // 否则会先按「无季」解析一次、再按真实季解析一次。
    guard let season else { return }
    // 先记下剧集行报的季：后端版本号或设置可能还没到，记下来后它们一到就能按这一季解析。
    hasSeasonOverride = true
    seasonOverride = season
    // 同一季正在解析：不重复启动，也不取消在途任务。
    if resolvingSeason == season, doubanResolutionTask != nil { return }
    // 这一季已经有结论且内容还在：如果是别的季在途，取消它；已经显示的内容保持这一季。
    // 没有内容时（这一季失败过，切走时失败卡已清掉）不能直接返回，否则评论区不加载、也没有重试入口。
    if lastResolutionSeason == season, doubanSourceBox.value != nil {
      cancelDoubanResolution()
      return
    }
    // 确认过没有条目的季：切走再切回来不重复识别；但如果这一季现在已有可用来源
    // （例如来源季晚到确认），继续走下面的来源判断，不能再用旧结论挡住。
    if hasConcludedMissingDoubanSource(for: season), !hasCurrentDoubanSource(season: season) {
      // 详情给的未分季兜底条目现在没显示（例如刚从另一季切回）：仍要按这一季试一次专属识别，
      // 失败后会重新落回兜底条目；兜底已经显示、或没有兜底时才直接返回。
      let fallback = unscopedDetailFallback
      // 和 `handleMissingDoubanResolution` 同一判据：只有季号为空的同一条目才算「兜底已展示」，
      // 别的季识别出同一个豆瓣 ID 时不能当成兜底，否则切回来会沿用带季号的内容。
      let currentSource = doubanSourceBox.value
      let isShowingFallback =
        fallback.map {
          currentSource?.season == nil && currentSource?.doubanID == $0.doubanID
        } ?? false
      if fallback == nil || isShowingFallback {
        cancelDoubanResolution()
        // 结论状态也要切回这一季：否则上一季返回的失败卡和重试按钮会留在这一季画面上。
        // 还显示着别的季的条目时继续沿用，不换成说明。
        missingDoubanSourceReason = doubanSourceBox.value == nil ? .notFound : nil
        lastResolutionSeason = season
        // 别的入口可能刚确认了映射：和页面重入走同一次复查，命中就重新解析。
        if allowsRequests {
          recheckConfirmedDoubanMappingIfNeeded(season: season)
        }
        return
      }
    }
    // 门禁不满足（会话未就绪）时也要取消在途解析，否则旧季的结果仍会落到新季页面。
    cancelDoubanResolution()
    guard allowsRequests, canResolveDoubanSources else { return }
    guard canStartDoubanResolution(season: season) else { return }
    // 新季能直接使用来源条目：不发 IMDb 直查和名称识别，评论按现有逻辑清空后重拉。
    if let resolution = routeDoubanResolution(season: season) {
      applyRouteDoubanResolution(resolution, season: season)
      return
    }
    // 行和已经加载的内容都留在视图里：新季查不到时沿用上一季的评论（豆瓣推荐也不随季刷新，
    // 不同季的推荐差别不大）。只有解析成功才原地换成新内容。
    // 上一季没有条目的结论也留到这次解析完再换：解析期间显示加载卡，先清掉会让整行消失再出现。
    startDoubanDiscussionResolution()
  }

  private enum DoubanResolutionOutcome {
    case resolved(DoubanDiscussionResolution)
    /// 后端按片名也没找到对应的豆瓣条目。
    case notFound
    /// 后端识别出错（网络、接口、解码），不能据此断定「没有」。
    case failed
    /// 解析途中会话变了：结论属于别的会话，整轮作废。
    case stale
  }

  private func resolveDoubanDiscussion(
    detail: MediaInfo,
    season: Int?,
    seasonYear: String?,
    lookups: any DoubanDiscussionLookups,
    snapshot: APIServiceSessionSnapshot
  ) async -> DoubanResolutionOutcome {
    // 会话快照由发起解析的外层任务冻结后传进来：整条解析链（IMDb 编号搜索 + 后端识别）用同一个快照。
    guard !Task.isCancelled else { return .stale }
    // 1. 来源条目：这一季能直接用来源 ID 时不再发任何识别请求。
    if let routeResolution = routeDoubanResolution(season: season) {
      return .resolved(routeResolution)
    }
    guard let mediaType = DoubanDiscussionAvailability.normalizedMediaType(detail.type) else {
      return .notFound
    }
    // 2. 详情自带：能用详情 ID 时直接用，分季条目只在当前季匹配时使用。
    if let resolution = detailDoubanResolution(mediaType: mediaType, season: season) {
      return .resolved(resolution)
    }
    // 3. 后端确认过的 TMDB → 豆瓣关系反查：和 IMDb / 名称识别一样按反向识别处理，受豆瓣开关控制。
    //    特别篇（第 0 季）也能用：后端明确确认过 TMDB 第 0 季的对应关系，确认关系本身就是证据。
    //    整剧关系不进反向索引；选着自定义剧集组时 `season` 是 nil，不会把组内序号当成 TMDB 季号去查。
    if let resolution = await mappingDoubanResolution(
      detail: detail, mediaType: mediaType, season: season)
    {
      guard apiService.isSessionUnchanged(from: snapshot) else { return .stale }
      return .resolved(resolution)
    }
    // 特别篇（第 0 季）：豆瓣按季分条目，搜索和识别都拿不到「这一季是特别篇」的证据，
    // 与其把第一季的条目标成特别篇，不如按没找到处理。
    if season == 0 { return .notFound }
    // 4. 按 IMDb 编号搜豆瓣：电影和第一季剧集可信，第 2 季起跳过（豆瓣剧集按季分条目）。
    //    出错时不影响结论，以后端按片名找的结果为准：豆瓣这个接口长期用不了时，也不能一直提示加载失败。
    if DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: mediaType, season: season),
      let imdbID = DoubanDiscussionLookupPlan.normalizedIMDbID(detail.imdb_id)
    {
      do {
        if let doubanID = DoubanDiscussionAvailability.normalizedDoubanID(
          try await lookups.doubanID(imdbID: imdbID))
        {
          guard apiService.isSessionUnchanged(from: snapshot) else { return .stale }
          return .resolved(
            DoubanDiscussionResolution(
              doubanID: doubanID, mediaType: mediaType, season: season, origin: .imdb))
        }
      } catch is CancellationError {
        return .failed
      } catch {
        Logger.debug("按 IMDb 编号搜豆瓣失败: \(error)")
      }
    }
    // 5. 后端名称识别，剧集把季号拼进查询词。进入后端请求之前再核一次会话：
    // 会话变了就不能用新会话替原会话做识别。
    guard apiService.isSessionUnchanged(from: snapshot) else { return .stale }
    guard let title = DoubanDiscussionIdentity.normalized(detail.title) else { return .notFound }
    do {
      let lookupYear = seasonYear ?? ((season ?? 0) < 2 ? detail.year : nil)
      if let doubanID = try await lookups.doubanID(
        title: title, aliases: Self.discussionAliases(detail), year: lookupYear, type: mediaType,
        season: season)
      {
        guard apiService.isSessionUnchanged(from: snapshot) else { return .stale }
        return .resolved(
          DoubanDiscussionResolution(
            doubanID: doubanID, mediaType: mediaType, season: season, origin: .recognition))
      }
    } catch is CancellationError {
      return .failed
    } catch {
      Logger.debug("豆瓣名称识别失败: \(error)")
      return .failed
    }
    return .notFound
  }

  /// 有剧集行时，详情 ID 只用在同一季。豆瓣卡片入口要求详情明确给出匹配的季号。
  private func detailDoubanResolution(mediaType: String, season: Int?) -> DoubanDiscussionResolution? {
    if mediaType == "电视剧" {
      if let source = episodeDetailDoubanSource {
        return source.season == season ? source : nil
      }
      if hasDoubanRouteSource {
        guard let detailSeason = detail.season, detailSeason >= 0, detailSeason == season
        else { return nil }
      }
    }
    guard let doubanID = DoubanDiscussionAvailability.normalizedDoubanID(detail.douban_id)
    else { return nil }
    return DoubanDiscussionResolution(
      doubanID: doubanID, mediaType: mediaType,
      // 负季号是脏数据：胶囊不能渲染成「第-1季」，按无季处理。
      season: MediaIdentifier.validSeason(detail.season), origin: .detail)
  }

  /// 后端确认过的 TMDB → 豆瓣关系反查。剧集必须有明确的 TMDB 季（整剧关系不进反向索引）；
  /// 选着自定义剧集组时剧集行报的季是 nil，不能把组内序号当成 TMDB 季号去查。
  private func mappingDoubanResolution(
    detail: MediaInfo, mediaType: String, season: Int?
  ) async -> DoubanDiscussionResolution? {
    guard let tmdbType = Self.normalizedTMDBType(detail.type),
      let tmdbID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id)
    else { return nil }
    let tmdbSeason = tmdbType == "tv" ? season : nil
    if tmdbType == "tv", tmdbSeason == nil { return nil }
    guard let source = await apiService.confirmedSource(
      source: "douban", tmdbType: tmdbType, tmdbID: tmdbID, tmdbSeason: tmdbSeason)
    else { return nil }
    // 豆瓣接口和跳转按豆瓣条目自己的类型：跨类型关系（豆瓣剧集 ↔ TMDB 电影等）不能套用 TMDB 页的类型。
    // 豆瓣条目是电影时不带季号。
    let sourceMediaType = TMDBRouteOrigin.doubanMediaType(forSourceType: source.type) ?? mediaType
    return DoubanDiscussionResolution(
      doubanID: source.mediaID, mediaType: sourceMediaType,
      season: sourceMediaType == "电影" ? nil : season, origin: .mapping)
  }

  /// 某一季的首播年：分季数据、剧目录、详情自带的季详情，谁有就用谁。
  /// 名称识别带它区分同名剧；取不到时第 2 季起不带年份（不能拿整剧年份去卡，否则一定匹配不到）。
  private func seasonAirYear(_ season: Int) -> String? {
    // 只用默认编排的季目录：选着自定义剧集组时，组内序号对应的不是这一季。
    let sources = [
      preloadTask?.seasonViewModel?.defaultOrderingSeasonInfos, episodeSeasons, detail.season_info,
    ]
    for seasons in sources {
      guard let raw = seasons?.first(where: { $0.season_number == season })?.air_date else {
        continue
      }
      let year = String(raw.prefix(4))
      if year.count == 4, year.allSatisfy(\.isNumber) { return year }
    }
    return nil
  }

  /// 详情换成另一条媒体时丢掉旧条目的解析结论和已请求记录，整块重新来。
  private func resetDoubanDiscussion() {
    cancelDoubanResolution()
    confirmedMappingRecheckTask?.cancel()
    confirmedMappingRecheckTask = nil
    confirmedMappingRecheckGeneration &+= 1
    doubanSourceBox.value = nil
    lastResolvedDoubanSource = nil
    fixedDoubanJumpSource = nil
    hasStartedDoubanResolution = false
    hasDoubanDiscussionSource = false
    missingDoubanSourceReason = nil
    lastResolutionFailed = false
    requestedDoubanKinds.removeAll()
    hasUserChosenDoubanKind = false
    doubanDiscussionKind = .comment
    missingDoubanSeasons.removeAll()
    hasRequestedDoubanRecommendations = false
    hasDoubanRecommendationsSource = false
    pinnedDoubanSourceBox.value = nil
    doubanRecommendPaginator.clear()
    doubanCommentsPaginator.clear()
    doubanReviewsPaginator.clear()
  }

  /// 完整详情的 TMDB 编号或类型和入栈目标不一致：来源信息作废，按普通 TMDB 页处理。
  /// - Returns: 是否发生了作废；后续 apply 需要据此补一次普通解析。
  @discardableResult
  private func validateRouteOrigin(against detail: MediaInfo) -> Bool {
    guard let origin = tmdbRouteOrigin else { return false }
    let tmdbID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id)
    let tmdbType = Self.normalizedTMDBType(detail.type)
    guard MediaIdentifier.normalizeSource(detail.source) == "themoviedb",
      tmdbID == origin.tmdbID, tmdbType == origin.tmdbType
    else {
      invalidateRouteOrigin()
      return true
    }
    return false
  }

  /// 撤掉来源按钮，清空豆瓣与来源推荐分页器，并让在途解析结果失效。
  private func invalidateRouteOrigin() {
    guard tmdbRouteOrigin != nil else { return }
    tmdbRouteOrigin = nil
    routeOriginBox.value = nil
    routeSeasonConfirmationTask?.cancel()
    routeSeasonConfirmationTask = nil
    resetDoubanDiscussion()
    hasRequestedSourceRecommendations = false
    hasSourceRecommendationsSource = false
    sourceRecommendPaginator.clear()
    lastResolutionSeason = nil
  }

  private static func normalizedTMDBType(_ type: String?) -> String? {
    MediaIdentifier.normalizedTMDBType(type)
  }

  /// 设置导航来源。只允许在页面创建时写入；完整详情应用时再校验是否仍是同一条目。
  func setTMDBRouteOrigin(_ origin: TMDBRouteOrigin?) {
    tmdbRouteOrigin = origin
    routeOriginBox.value = origin
  }

  /// 卡片自带 tmdb_id、来源季 ≥ 2 时，用来源 ID 和来源季向后端确认一次 TMDB 季。
  /// 只查一次、不阻塞页面，也不受豆瓣开关控制；结果晚到不改剧集行已选中的季。
  private func confirmRouteSeasonIfNeeded() {
    guard hasAppliedFullDetail, !hasRequestedRouteSeasonConfirmation,
      let origin = tmdbRouteOrigin,
      origin.source == "douban",
      origin.needsSeasonConfirmation,
      origin.tmdbType.lowercased() == "tv",
      origin.tmdbSeason == nil,
      let sourceSeason = origin.sourceSeason,
      sourceSeason >= 2,
      apiService.supportsSharedMediaMapping
    else { return }
    hasRequestedRouteSeasonConfirmation = true
    let confirmationItem = MediaInfo(
      source: origin.source,
      media_id: origin.mediaID,
      title: detail.title,
      type: origin.displaySourceType,
      year: detail.year,
      season: sourceSeason
    )
    let snapshot = apiService.sessionSnapshot()
    routeSeasonConfirmationTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.routeSeasonConfirmationTask = nil }
      let resolution: TMDBTargetResolution?
      do {
        // 带上发起时的会话：任务排队期间换了服务器时不发请求，旧页面的按需查找不能写进新服务器。
        resolution = try await MediaActionHandler.mappedTMDBTarget(
          for: confirmationItem, apiService: self.apiService, expectedSession: snapshot,
          propagatesFailure: true)
      } catch is CancellationError {
        self.resetRouteSeasonConfirmationAttempt(origin: origin)
        return
      } catch {
        // 网络/接口失败不能当成「确认没有映射」：放开标记，下次重新进入页面或相关条件变化时再试。
        Logger.debug("TMDB 季确认失败: \(error)")
        self.resetRouteSeasonConfirmationAttempt(origin: origin)
        return
      }
      guard !Task.isCancelled else {
        self.resetRouteSeasonConfirmationAttempt(origin: origin)
        return
      }
      guard self.apiService.isSessionUnchanged(from: snapshot) else {
        self.resetRouteSeasonConfirmationAttempt(origin: origin)
        return
      }
      guard !self.isPopped, self.tmdbRouteOrigin == origin,
        let target = resolution?.target,
        MediaIdentifier.validNumericIdentifier(target.tmdb_id) == origin.tmdbID,
        Self.normalizedTMDBType(target.type) == origin.tmdbType,
        let confirmedSeason = target.tmdbSeasonHint
      else { return }
      self.applyConfirmedRouteSeason(confirmedSeason, origin: origin)
    }
  }

  /// 这次确认没有得出「有映射 / 没有映射」的结论（取消、会话变化、请求失败）：
  /// 页面还在、来源也没换时放开标记，下一次重新进入页面或相关条件变化时还能再确认一次。
  private func resetRouteSeasonConfirmationAttempt(origin: TMDBRouteOrigin) {
    guard !isPopped, tmdbRouteOrigin == origin else { return }
    hasRequestedRouteSeasonConfirmation = false
  }

  private func applyConfirmedRouteSeason(_ season: Int, origin: TMDBRouteOrigin) {
    let updated = origin.confirmingTMDBSeason(season)
    tmdbRouteOrigin = updated
    routeOriginBox.value = updated
    // 这一季之前已经解析过（例如反查没查到），确认结果晚到时要把结论清掉；
    // 否则用户切回这一季会被「已经有结论」挡住，来源条目永远用不上。
    if lastResolutionSeason == season {
      lastResolutionSeason = nil
    }
    // 晚到的确认只影响内容匹配，不改变剧集行已经选好的季。
    guard pageSeason() == season,
      canResolveDoubanSources,
      let resolution = routeDoubanResolution(season: season)
    else { return }
    cancelDoubanResolution()
    applyRouteDoubanResolution(resolution, season: season)
  }

  /// 重新拉取某一类的第一页。分页器同步进入首屏加载中，状态卡不会在任务启动前闪成失败；
  /// 再次重试或离页取消会让上一轮加载提前结束，结束时的状态不是「空」，不会误切分类。
  private func runDoubanDiscussionFirstPage(_ kind: DoubanDiscussionEntry.Kind) {
    let paginator = doubanPaginator(for: kind)
    let load = paginator.startRefresh()
    // 记下这一轮的分页代际：期间换条目/换季重置过分页器时，旧回调的「空」结论不属于当前条目。
    let token = paginator.listIdentity
    Task { @MainActor [weak self] in
      await load.value
      // 页面已离场：不再补拉另一类，也不在退场画面上切换分类。
      guard let self, !self.isPopped, paginator.listIdentity == token,
        self.doubanRowState(for: kind) == .empty
      else { return }
      let other: DoubanDiscussionEntry.Kind = kind == .comment ? .review : .comment
      let otherState = self.doubanRowState(for: other)
      // 另一类还没请求过就先补一次：确认它也没有内容之前，不能只剩空状态卡、甚至整块隐藏。
      if otherState == .idle, !self.requestedDoubanKinds.contains(other) {
        self.startDoubanDiscussionIfNeeded(other)
      }
      // 用户没亲手选过分类时自动改看另一类；另一类也确认为空就停在原地，避免来回切。
      if !self.hasUserChosenDoubanKind, otherState != .empty {
        self.doubanDiscussionKind = other
      }
    }
  }

  @Published private(set) var hasAppliedFullDetail = false

  /// 页面创建时传入的就是完整详情（焦点预载命中，且不在等 TMDB 目标）：
  /// 首帧就可以直接挂 backdrop，不必等 `.task` 里的 `applyFullDetail`。
  private(set) var isBuiltFromFullDetail = false

  func markBuiltFromFullDetail() {
    isBuiltFromFullDetail = true
  }

  /// 页面重新激活时，对处于“成功空终态”的推荐/相似/演员分页各重试一次。
  func refreshSuccessEmptySections() async {
    if recommendPaginator.items.isEmpty, !recommendPaginator.isLoading, !recommendPaginator.hasError,
      !recommendPaginator.hasMore
    {
      await recommendPaginator.refresh()
    }
    if similarPaginator.items.isEmpty, !similarPaginator.isLoading, !similarPaginator.hasError,
      !similarPaginator.hasMore
    {
      await similarPaginator.refresh()
    }
    if actorsPaginator.items.isEmpty, !actorsPaginator.isLoading, !actorsPaginator.hasError,
      !actorsPaginator.hasMore
    {
      await actorsPaginator.refresh()
    }
  }

  /// 这一页是名称识别跳过来的：按年份核对一次，明显不是同一部（来源年份和这部的首播、各季首播或上映年
  /// 都差一年以上）的记进反向缓存，来源以后不再跳到这里。页面照常显示，不打断用户。
  private func verifyNameRecognizedRoute(against fullDetail: MediaInfo) {
    guard let check = routeMedia.nameRecognitionCheck, check.isContradicted(by: fullDetail) else {
      return
    }
    let apiService = apiService
    let serverKey = apiService.baseURL
    Task { await apiService.rejectNameRecognition(check, serverKey: serverKey) }
  }

  /// 应用完整的媒体详情数据并加载辅助内容。
  /// 在 fullDetail 加载完成后调用，负责：
  /// 1. 设置 detail、更新背景图、派生演职员等所有依赖属性（同步，立即生效）
  /// 2. 自动启动演职员、推荐、相似内容的网络加载（异步，不阻塞调用方返回）
  /// 3. 加载第二页相关内容，供页面判断首行是否就绪
  func applyFullDetail(_ fullDetail: MediaInfo) {
    // 预载命中时 VM 一开始拿到的就是完整详情：第一次应用就要校验入栈目标是否仍是同一条目。
    let routeOriginInvalidated = validateRouteOrigin(against: fullDetail)
    let previousIdentity = detail.identity
    self.detail = fullDetail
    detailBox.value = fullDetail  // 同步更新引用盒子，让 Paginator 闭包读取最新数据
    // 剧集行按 `episodeTMDBID` 决定是否重建：只有 TMDB 编号变化（或变成非剧集卸载）时旧结论才失效；
    // 编号未变（例如作废来源、或同编号身份变化）时剧集行不会重报，保留已记录的结论避免豆瓣按钮一直转圈。
    if episodeRowCannotReportSeasonTMDBID != MediaDetailEpisodeSeasons.tmdbID(for: fullDetail) {
      episodeRowCannotReportSeasonTMDBID = nil
    }
    // 详情换成另一条媒体（重试拿到了别的条目）或本文来源被作废时，旧的豆瓣条目结论不能再沿用。
    if hasAppliedFullDetail,
      previousIdentity != fullDetail.identity || routeOriginInvalidated
    {
      hasSeasonOverride = false
      seasonOverride = nil
      lastResolutionSeason = nil
      resetDoubanDiscussion()
      // 换了条目就按新详情重新解析，不能停在旧条目的空状态。
      loadDoubanDiscussionIfNeeded()
    }
    setBackground()

    guard !hasAppliedFullDetail else { return }
    hasAppliedFullDetail = true
    verifyNameRecognizedRoute(against: fullDetail)
    // 完整详情没有可用身份或不提供应用内播放（如媒体类型不支持）：播放占位到此为止，不再等入库核对的结果。
    if fullDetail.identity == nil || !apiService.playbackAvailability.offers(mediaType: fullDetail.type) {
      endPlayButtonPlaceholder()
    }
    // 卡片自带 tmdb_id 的来源季 ≥ 2：后台确认一次，不阻塞首屏。
    confirmRouteSeasonIfNeeded()

    // 从完整详情中派生演职员数据，作为 API 加载前的快速初始显示
    let directors = fullDetail.resolvedDirectors
    uniqueDirectors = StaffManager.processCrew(persons: directors, apiService: apiService)
    let finishBatch = apiService.accountData.beginDetailSuggestionBatch()
    // 从完整演职员里选热门人物，分页返回的其他人共用剩余额度。
    relatedPeople.collectPersons(uniqueDirectors, actors: fullDetail.actors ?? [], source: fullDetail.source)
    // 详情本身的片名也收：从主屏货架、链接直接打开的详情，片名没在任何列表里出现过。
    apiService.accountData.collectSearchMedia([fullDetail], tier: .personal)
    heroTopStaff = StaffManager.getTopGroupedStaff(from: directors, count: 1)
    // 先按人合并再取前四：TMDB 的演员表里，同一个人饰演几个角色就有几条，先截断会凑不满四人。
    // 空名也先剔掉：Hero 只写名字（见 `MediaDetailView.heroCredits`），空名会白占一个名额。
    // 只在 Hero 取样时过滤，不放进 `mergeActors`，演员行收不收无名者是另一回事。
    // 分页第一页来自同一份演员表，去重后不足四人时没有别人可补，所以下面只在完全为空时才用分页补。
    heroTopActors = Array(
      StaffManager.processActors(persons: fullDetail.actors ?? [])
        .filter { !($0.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        .prefix(4))

    startMediaServerExistsCheck(initialLibraryLookup)

    // 进入详情页就拉豆瓣短评/影评第一页：独立任务、不参与首屏就绪判断、不做任何预载。
    loadDoubanDiscussionIfNeeded()
    // 来源推荐只在这一步加载：预载链路不碰，也不随季切换。
    loadSourceRecommendationsIfNeeded()

    // 异步加载网络数据（不阻塞调用方返回，数据到达后渐进显示）
    relatedContentTask = Task { [weak self] in
      defer { finishBatch?() }
      guard let self else { return }
      defer {
        relatedContentChildTasks.removeAll()
        relatedContentTask = nil
      }

      // 1. 并发启动演职员、推荐和相似内容加载，并保存句柄供 Pop 取消。
      let actorsTask = Task { @MainActor [weak self] in
        guard let self else { return }
        await actorsPaginator.refresh()
      }
      let recommendTask = Task { @MainActor [weak self] in
        guard let self else { return }
        await recommendPaginator.refresh()
      }
      let similarTask = Task { @MainActor [weak self] in
        guard let self else { return }
        await similarPaginator.refresh()
      }
      relatedContentChildTasks = [actorsTask, recommendTask, similarTask]

      // 2. 优先等待演员信息加载完成，用于快速更新 Hero 区域和判断首行就绪
      await actorsTask.value
      guard !Task.isCancelled else { return }

      if heroTopActors.isEmpty {
        heroTopActors = Array(actorsPaginator.items.prefix(4))
      }

      // 有演职员时无需等待推荐和相似内容，分季行是否优先由当前权限决定。
      if !actorsPaginator.items.isEmpty || !uniqueDirectors.isEmpty {
        isRelatedRowReady = true
      }

      _ = await (recommendTask.value, similarTask.value)
      guard !Task.isCancelled else { return }
      if !isRelatedRowReady { isRelatedRowReady = true }
    }
  }

  /// 离场前抄一份行尾展示状态：`cancel()` 之后 `isLoadingMore` 立刻变 false。
  ///
  /// 用 `isPopped` 做一次性门禁：目标交接替换来源页的分支没有一次性标记，重复调用时不能再用
  /// 取消后的实时值覆盖冻结值，否则退场帧上的加载指示会被冲成空。调用点必须在
  /// `isPopped = true` 之前。
  private func freezeRowTailsForPop() {
    guard !isPopped else { return }
    frozenShelfTails = [
      actorsPaginator.listID: Self.liveShelfTail(for: actorsPaginator),
      recommendPaginator.listID: Self.liveShelfTail(for: recommendPaginator),
      similarPaginator.listID: Self.liveShelfTail(for: similarPaginator),
      doubanRecommendPaginator.listID: Self.liveShelfTail(for: doubanRecommendPaginator),
      sourceRecommendPaginator.listID: Self.liveShelfTail(for: sourceRecommendPaginator),
    ]
    frozenDoubanRows = Dictionary(
      uniqueKeysWithValues: DoubanDiscussionEntry.Kind.allCases.map { kind in
        let paginator = doubanPaginator(for: kind)
        return (
          kind,
          FrozenDoubanRowDisplay(
            state: doubanRowState(for: kind),
            isLoadingMore: paginator.isLoadingMore,
            hasError: paginator.hasError
          )
        )
      })
  }

  /// 页面离场后调用：Pop 出 NavigationPath，或被目标交接替换。
  /// 这里只取消本页的在途工作，不改写本页的结论与等待状态（订阅、豆瓣解析等）：
  /// 转场中 SwiftUI 还会重绘这一页 `PresentationTransitionRetention.duration` 那么久，
  /// 出栈时落下的状态会在退场画面里闪一下。
  func cancelForPop() {
    cancelHeaderSubscription()
    subscriptionObservation = nil
    movieLibraryRefresh?.cancel()
    movieLibraryRefresh = nil
    playbackAvailabilityObservation = nil
    cardMappingObservation = nil
    cardInterest = nil
    playbackEndObservations.removeAll()
    mediaServerExistsTask?.cancel()
    mediaServerExistsTask = nil
    movieLibraryDeadline?.cancel()
    movieLibraryDeadline = nil
    cancelProgressLoad()
    relatedContentTask?.cancel()
    relatedContentTask = nil
    relatedContentChildTasks.forEach { $0.cancel() }
    relatedContentChildTasks.removeAll()
    // 转场里还会渲染：先记下五条货架行与豆瓣两行的展示状态，取消分页后尾部指示、重试入口和失败卡都不变。
    // 冻结用 `isPopped` 做一次性门禁，所以必须排在置位之前。
    freezeRowTailsForPop()
    isPopped = true
    actorsPaginator.cancel()
    recommendPaginator.cancel()
    similarPaginator.cancel()
    doubanCommentsPaginator.cancel()
    doubanReviewsPaginator.cancel()
    doubanRecommendPaginator.cancel()
    sourceRecommendPaginator.cancel()
    routeSeasonConfirmationTask?.cancel()
    routeSeasonConfirmationTask = nil
    confirmedMappingRecheckTask?.cancel()
    confirmedMappingRecheckTask = nil
    confirmedMappingRecheckGeneration &+= 1
    cancelDoubanResolution(keepsDisplayState: true)
    // 预载任务留在这里不置空：任务由页面容器持有，取消与释放归预载器的 owner 计数
    // （Pop 走 `releaseNavigation`，目标交接走 `releaseReplacedNavigation`）。
    // 清掉这份引用只会让 `isSubscribed` 在转场里读成未订阅，把「已订阅」翻回「订阅」。
  }

  /// 详情最终加载失败：结束待定占位；已确认的播放目标和跳转链接由原流程处置。
  func detailLoadDidFail() {
    endMovieLibraryWait()
    endPendingLibraryJump()
    endPlayButtonPlaceholder()
  }

  /// 收起首帧播放占位：占位只等第一次核对，核对有了结果（或不再进行）就结束。
  /// 已经确认的播放目标不受影响，按钮由目标接着显示。
  private func endPlayButtonPlaceholder() {
    cardInterest = nil
    if showsPlayButtonPlaceholder { showsPlayButtonPlaceholder = false }
    finishCardStatus()
  }

  /// 跳转按钮还停在「加载中」时结束它：保留按钮但改成「不可用」，不让它永远转圈。
  private func endPendingLibraryJump() {
    guard libraryJumpState == .pending else { return }
    libraryJumpState = .unavailable
  }

  /// 映射预载与详情并行。本机已有的关系不会再发通知，按本次查库的来源和季号直接读取。
  private func hasStatusMapping(for query: MediaStatusQuery) async throws -> Bool {
    guard apiService.supportsMediaStatusMapping, let identity = detail.identity,
      identity.source != "themoviedb" else { return false }
    if initialLibraryLookup == .resolvedMapping || preloadTask?.backendConfirmedTMDBTarget != nil { return true }
    let mapping = try await apiService.fetchMediaMapping(
      identity: identity, type: query.mtype, season: query.season, cacheOnly: true)
    return mapping != nil
  }

  /// 单条查库不读取来源映射。映射补齐后用完整详情参与批查，和卡片共享同一次读取。
  private func libraryCardStatus(
    _ lookup: LibraryLookup, query: MediaStatusQuery, offersPlayback: Bool
  ) async throws -> MediaCardStatus? {
    let matchesCard = offersPlayback && lookup == .existingCard && query == cardQuery
    if matchesCard, let cached = apiService.sessionScope.mediaCardStatuses.cachedValue(for: query) {
      return cached
    }
    // 已确认映射时由共享缓存接续换票后的新批次。设置变化要重读，仍可加入同键的在途请求。
    if try await hasStatusMapping(for: query) {
      if lookup == .subscription { return try await apiService.mediaCardStatus(for: query, refresh: true) }
      return try? await apiService.mediaCardStatus(for: query, refresh: lookup == .fresh)
    }
    guard matchesCard else { return nil }
    return try await apiService.existingCardStatus(for: query)
  }

  /// 只有条目、来源映射和服务器目录都仍有效时，卡片命中才能代替详情查询。
  private func lookupLibraryItem(
    _ lookup: LibraryLookup, offersPlayback: Bool, snapshot: APIServiceSessionSnapshot
  ) async throws -> (item: MediaServerItemRef?, card: CardHit?) {
    let mappedFavorite = needsFavoriteLookup && (lookup == .resolvedMapping
      || (lookup == .fresh && initialLibraryLookup == .resolvedMapping))
    if offersPlayback || needsMovieLibrary || lookup == .subscription || mappedFavorite,
      let query = detailStatusQuery,
      apiService.backendVersion.supportsReading(APIService.mediaStatusServerMinimumVersion),
      let status = try await libraryCardStatus(lookup, query: query, offersPlayback: offersPlayback),
      let item = status.item {
      // 等齐连接核对再取缓存。同名服务器改指别处时，目录更新会作废旧条目。
      let catalog = offersPlayback ? try await apiService.sessionScope.playbackCoordinator.playbackServerCatalog() : nil
      try apiService.validateSessionSnapshot(snapshot)
      if query == detailStatusQuery, apiService.sessionScope.mediaCardStatuses.cachedValue(for: query) == status {
        return (item, catalog.map { CardHit(query: query, item: item, catalog: $0) })
      }
    }
    // 普通重进优先按已知归属核对编号。卡片明确未命中、按季查询和主动刷新仍查 MP。
    if lookup == .existingCard, offersPlayback, let query = detailStatusQuery, query == cardQuery,
      query.media_source == "themoviedb", query.season == nil,
      apiService.sessionScope.mediaCardStatuses.cachedValue(for: query) == nil,
      let item = try await apiService.sessionScope.playbackCoordinator.verifyLibraryID(
        for: query, expected: LibraryItemExpectation(media: detail)) {
      try apiService.validateSessionSnapshot(snapshot)
      if query == detailStatusQuery, apiService.sessionScope.mediaCardStatuses.cachedValue(for: query) == nil {
        return (item, nil)
      }
    }
    // 卡片未命中可能早于入库或来源映射，不能据此省略详情核对。
    try apiService.validateSessionSnapshot(snapshot)
    return (try await apiService.fetchMediaServerItemRef(media: detail, sourceSeason: sourceLookupSeason), nil)
  }

  private func loadMediaServerExists(_ lookup: LibraryLookup) async {
    // 普通账号能查电影入库的版本早于支持播放的版本。订阅查库不开放媒体库浏览和播放。
    let offersPlayback = apiService.playbackAvailability.offers(mediaType: detail.type)
    let needsJump = allowsLibraryJump && apiService.playbackAvailability.canReadMediaRows
    guard detail.identity != nil, offersPlayback || needsJump || needsFavoriteLookup || needsMovieLibrary else {
      endPendingLibraryJump()
      endPlayButtonPlaceholder()
      return
    }
    let snapshot = apiService.sessionSnapshot()
    let itemRef: MediaServerItemRef?
    let favoriteCatalog = apiService.sessionScope.playbackCoordinator.selectedServerCatalog
    let cardHit: CardHit?
    do {
      (itemRef, cardHit) = try await lookupLibraryItem(lookup, offersPlayback: offersPlayback, snapshot: snapshot)
      if cardHit != nil, canPreviewCardPlayback, !showsPlayButtonPlaceholder {
        showsPlayButtonPlaceholder = true
      }
    } catch is CancellationError {
      return
    } catch {
      // 入库查询失败不等于未入库：保留上一次确认的跳转链接、播放目标和剧集来源，
      // 只结束仍在等待的跳转占位；还没定下的播放仍可用合法的首页播放线索核对。
      Logger.error("检查媒体入库状态失败: \(error)")
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
      libraryLookupFailed = true
      endPendingLibraryJump()
      // 已经确认的播放目标或剧集来源保持原样；两者都还没有时，才用播放线索重试原核对流程。
      // 其余情况核对到此结束，占位一并收起。
      if inAppPlaybackTarget == nil, offersPlayback, episodePlayback == nil, let libraryItemHint {
        await publishPlaybackTarget(libraryItemHint, snapshot: snapshot)
      } else {
        endPlayButtonPlaceholder()
      }
      return
    }
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
    recordMovieLibraryItem(itemRef)
    let coordinator = apiService.sessionScope.playbackCoordinator
    let catalog = cardHit?.catalog ?? favoriteCatalog ?? coordinator.selectedServerCatalog
    let needsCatalog = catalog == nil && needsFavoriteLookup && itemRef?.server != nil
      && (apiService.canUseFavorites || offersPlayback)
    // 多服查找完成前，入库记录可能仍指向已删除的副本。卡片本身的归属不跟随播放选源。
    let verifyOwner = offersPlayback && needsFavoriteLookup && routeMedia.libraryCardServer == nil
      && itemRef != nil && (needsCatalog || (catalog?.playable.count ?? 0) > 1)
    if verifyOwner || needsCatalog { libraryFavorite = .lookup() }
    else { updateLibraryFavorite(itemRef, catalog: catalog) }
    // 跳转只看入库查询的原始结果：不能拿首页播放线索代查，否则同名识别的卡片会用
    // 自己的编号和同一张卡片的快照「对上」，把另一部作品的链接发布成可点。
    let excluded = itemRef?.server.map(apiService.usesMediaServer) == false
    async let libraryAppURLPublished: Void = publishLibraryAppURL(for: excluded ? nil : itemRef, snapshot: snapshot)
    if offersPlayback {
      if itemRef == nil, libraryItemHint == nil {
        cancelProgressLoad()
        installPlaybackTarget(nil)
        episodePlayback = nil
      }
      // 全局入库状态仍用于订阅。中转播放不能跨服搜外部编号，优先用当前卡片自己的条目核对。
      // 没有卡片线索时保留原归属，让直连服务器按作品编号找副本。
      if excluded, let hint = selectedCardPlaybackHint {
        await publishPlaybackTarget(hint, snapshot: snapshot)
      } else {
        await publishPlaybackTarget(itemRef ?? libraryItemHint, snapshot: snapshot, cardHit: cardHit)
      }
    } else {
      endPlayButtonPlaceholder()
    }
    if needsCatalog || verifyOwner {
      var current = coordinator.selectedServerCatalog
      if current == nil, !offersPlayback {
        current = try? await coordinator.playbackServerCatalog(waitForConnections: false)
      }
      if !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot), case .lookup = libraryFavorite {
        updateLibraryFavorite(itemRef, catalog: current ?? catalog)
      }
    }
    await libraryAppURLPublished
  }

  /// 单集和季卡片只可使用确认过的父剧编号。继续观看的电影沿用已核实的原始卡片。
  private var selectedCardPlaybackHint: MediaServerItemRef? {
    guard routeMedia.type == detail.type, routeMedia.tmdb_id == detail.tmdb_id,
      routeMedia.nameRecognitionCheck?.isContradicted(by: detail) != true,
      let catalog = apiService.sessionScope.playbackCoordinator.favoriteCatalog else { return nil }
    if let hint = libraryItemHint, let server = hint.server, case .server(let destination) = hint.origin,
      catalog.playableServer(named: server)?.destination == destination { return hint }
    guard let server = routeMedia.libraryCardServer, let destination = cardDestination,
      let owner = catalog.playableServer(named: server), owner.destination == destination else { return nil }
    let id: String
    if detail.type == "电视剧", case .confirmed(let seriesID) = routeMedia.librarySeriesHint {
      id = seriesID
    } else if let movie = confirmedMovieCard, movie.server == server {
      id = movie.itemID
    } else {
      return nil
    }
    return MediaServerItemRef(itemID: owner.playbackItemID(id), server: server, origin: .server(destination))
  }

  private func publishLibraryAppURL(
    for ref: MediaServerItemRef?, snapshot: APIServiceSessionSnapshot
  ) async {
    guard allowsLibraryJump else { return }
    let result = await resolveLibraryAppURL(for: ref)
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
    switch result {
    case .ready(let url, let item):
      setLibraryJumpState(.ready(url, item: item))
    case .unsupported:
      // 查询到的另一份条目打不开时，不收回导航时已确认的卡片链接。
      if !restoreConfirmedNavigationAppLink() {
        // 服务器类型确认打不开：收起（包括首帧按未知先给出的 pending）。
        setLibraryJumpState(.hidden)
      }
    case .unavailable:
      setLibraryJumpState(.unavailable)
    case .noItemLink:
      settleLibraryJumpWithoutLink()
    case .requestFailed:
      // 读不到不等于没有（同入库查询失败），但只对同一个条目成立：已经可点的链接正是这次查到的条目时保留；
      // 查到的是另一个条目时，旧链接不能代替它，按取不到链接收尾（导航时已确认的卡片链接照样恢复）。
      if libraryJumpState.item != ref { settleLibraryJumpWithoutLink() }
    case .hidden:
      setLibraryJumpState(.hidden)
    }
  }

  /// 取不到条目深链时：导航时已确认的卡片链接仍然有效，不能变成不可用；否则首页带跳转快照时
  /// 按钮已经显示，保留可见的不可用态，不当成按钮没存在过；没有快照的旧入口维持原语义：查不到就不显示。
  private func settleLibraryJumpWithoutLink() {
    guard !restoreConfirmedNavigationAppLink() else { return }
    setLibraryJumpState(
      libraryJumpSnapshot != nil && jumpSnapshotSupportsAppLink != false ? .unavailable : .hidden)
  }

  private func setLibraryJumpState(_ state: LibraryJumpButtonState) {
    if libraryJumpState != state { libraryJumpState = state }
  }

  /// 后面查到的另一份条目打不开时，恢复导航时已确认属于当前作品的卡片深链。
  /// 只有首页按条目自带编号确认过的快照才算数；按同名识别的不算。
  private func restoreConfirmedNavigationAppLink() -> Bool {
    guard let snapshot = libraryJumpSnapshot, snapshot.isConfirmedByNavigation,
      let appLink = snapshot.appLink, jumpSnapshotSupportsAppLink != false
    else { return false }
    setLibraryJumpState(.ready(appLink, item: snapshot.itemRef))
    return true
  }

  /// 卡片快照的类型是否支持跳转：nil 表示类型未知（按加载中处理），false 表示确认打不开。
  private var jumpSnapshotSupportsAppLink: Bool? {
    guard let snapshot = libraryJumpSnapshot else { return nil }
    guard apiService.usesMediaServer(snapshot.server) else { return false }
    if let cardDestination, let catalog = apiService.sessionScope.playbackCoordinator.favoriteCatalog,
      catalog.server(named: snapshot.server)?.destination != cardDestination { return false }
    guard let serverType = snapshot.serverType else { return nil }
    return MediaLibraryAppLink.isSupported(serverType: serverType)
  }

  private enum LibraryAppURLResult {
    /// 能打开的深链，和它是按哪个条目取得的（见 `LibraryJumpButtonState.item`）。
    case ready(URL, item: MediaServerItemRef)
    /// 条目所在服务器确认打不开 App（或类型认不出）。
    case unsupported
    /// 没有入库条目，卡片链接又不能确认属于当前作品。
    case unavailable
    /// 接口正常返回，但给不出能定位到条目的深链（如只能打开 App 首页的裸 `plex://`）。
    case noItemLink
    /// 读服务器配置或播放地址失败，没有得出结论。
    case requestFailed
    case hidden
  }

  /// 「跳转媒体库」的 App 深链。按入库条目所属的服务器确定类型，
  /// 服务器编号和播放地址和 Web 一样向 `/mediaserver/play` 要。确定不了类型、类型打不开或读不到时分别返回原因。
  private func resolveLibraryAppURL(for ref: MediaServerItemRef?) async -> LibraryAppURLResult {
    guard apiService.playbackAvailability.canReadMediaRows else { return .hidden }
    // 卡片快照和入库条目对得上、又带精确深链时直接复用：不再按条目编号逐台查 `/mediaserver/play`。
    if let ref, let snapshot = libraryJumpSnapshot, snapshot.matches(ref),
      let appLink = snapshot.appLink, jumpSnapshotSupportsAppLink != false
    {
      return .ready(appLink, item: ref)
    }
    // 入库查询没给出条目：只有导航时已确认属于当前作品的卡片深链可以回退；
    // 按同名识别打开的条目不能用卡片链接，避免跳到另一部同名作品。
    guard let ref else {
      guard let snapshot = libraryJumpSnapshot else { return .hidden }
      if jumpSnapshotSupportsAppLink == false { return .hidden }
      if snapshot.isConfirmedByNavigation, let appLink = snapshot.appLink {
        return .ready(appLink, item: snapshot.itemRef)
      }
      return .unavailable
    }
    // 和播放失败弹窗共用同一个判断，避免两处对“能不能跳”给出不同答案。
    let result = await apiService.resolveMediaServerAppURL(serverName: ref.server, itemID: ref.itemID)
    switch result {
    case .ready(let url): return .ready(url, item: ref)
    case .unavailable: return .hidden
    case .unsupportedServer: return .unsupported
    case .noItemLink: return .noItemLink
    case .failed: return .requestFailed
    }
  }

  private func publishPlaybackTarget(
    _ libraryRef: MediaServerItemRef?, snapshot: APIServiceSessionSnapshot,
    cardHit lookupHit: CardHit? = nil
  ) async {
    let coordinator = apiService.sessionScope.playbackCoordinator
    movieDiscSearchTarget = nil
    defer {
      if !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) { endPlayButtonPlaceholder() }
    }
    do {
      let catalog: PlaybackServerCatalog
      if let lookupHit { catalog = lookupHit.catalog }
      else { catalog = try await coordinator.playbackServerCatalog() }
      // 全局记录所属服务器没有参与查找时，选中范围内未命中不能否定该记录或触发补查。
      let cardHit = lookupHit?.item.server.map(apiService.usesMediaServer) == false ? nil : lookupHit
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
      if let query = detailStatusQuery, query == cardQuery, query.media_source == "themoviedb" {
        coordinator.rememberLibraryID(libraryRef, for: query, in: catalog)
      }
      guard catalog.hasPlayableServer else {
        if detail.type == "电视剧", apiService.canReadLocalDisc { episodePlayback = EpisodePlaybackSource(libraryItem: nil) }
        return
      }
      if detail.type == "电视剧" { episodePlayback = EpisodePlaybackSource(libraryItem: libraryRef?.bound(in: catalog)) }
      guard let libraryRef else { return }
      let expected = LibraryItemExpectation(media: detail)
      if catalog.playable.count > 1,
        expected.kind == .movie || (detail.type == "电视剧" && MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil) {
        // 多台服务器共用一轮并发查找。首份命中就开放入口，等待首选期间也能打开选项。
        // 保留原入库 ID 的归属，否则先返回的另一台会挤掉只能靠入库 ID 核实的副本。
        let ref = libraryRef.bound(in: catalog)
        let target = PlaybackTarget.libraryItem(itemID: ref.itemID, expected: expected, owner: ref.server, origin: ref.origin)
        // 新旧目标不同时，原来的播放按钮不能等待另一台服务器的决定。
        if let previous = inAppPlaybackTarget, previous != target {
          installPlaybackTarget(nil)
          showsPlayButtonPlaceholder = true
        }
        startWatchProgressLoad(target, locating: true, cardHit: cardHit)
        if let task = seriesProgressTask {
          _ = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        return
      }
      var rejected = false
      let target = try await coordinator.locateLibraryItem(
        libraryRef, expected: expected, catalog: catalog, onRejected: { rejected = true })
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
      if rejected, detail.type == "电影" { rejectMovieLibraryItem(libraryRef) }
      let missing = target == nil && (detail.type != "电影" || rejected)
      if target == nil, let cardHit {
        let replacement = await refreshMissingCardItem(cardHit, rejected: missing)
        guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
        if missing || replacement != nil {
          applyCardRecheck(cardHit, replacement: replacement, rejected: missing)
          await publishPlaybackTarget(replacement, snapshot: snapshot)
          return
        }
      }
      if let replacement = target?.libraryItemRef,
        replacement.itemID != libraryRef.itemID || replacement.server != libraryRef.server {
        recordMovieLibraryItem(replacement)
        acceptFavoriteReplacement(replacement)
      } else if missing {
        withdrawRejectedMovieItem()
        if let owner = libraryRef.server, catalog.playableServer(named: owner) != nil {
          acceptFavoriteReplacement(nil)
        }
      }
      installPlaybackTarget(target)
      if let target { startWatchProgressLoad(target, cardHit: cardHit) }
    } catch is CancellationError {
      return
    } catch {
      Logger.warning("读取媒体服务器配置失败: \(error.localizedDescription)")
    }
  }

  /// 其他服务器上补查到的播放线索不能取代仍然有效且归属明确的卡片。
  private func applyCardRecheck(
    _ hit: CardHit, replacement: MediaServerItemRef?, rejected: Bool, progressID: UUID? = nil
  ) {
    guard rejected || (hit.item.server == nil && replacement != nil) else { return }
    updateLibraryFavorite(replacement, catalog: hit.catalog)
    if let progressID, supersededMovieProgressID == progressID { return }
    if let replacement { recordMovieLibraryItem(replacement) }
    else if rejected { withdrawRejectedMovieItem() }
  }

  /// 卡片未能定位播放目标时补查一次。只有原编号明确失效时才淘汰它的缓存。
  private func refreshMissingCardItem(_ hit: CardHit, rejected: Bool) async -> MediaServerItemRef? {
    guard !isPopped, !Task.isCancelled, hit.query == detailStatusQuery else { return nil }
    let cache = apiService.sessionScope.mediaCardStatuses
    func discardRejectedItem() {
      if rejected, let cached = cache.cachedValue(for: hit.query)?.item, !hit.isReplacement(cached) {
        cache.removeCachedValue(forKey: hit.query)
      }
    }
    discardRejectedItem()
    do {
      if try await !hasStatusMapping(for: hit.query) {
        let item = try await apiService.fetchMediaServerItemRef(media: detail, sourceSeason: sourceLookupSeason)
        if let item, hit.isReplacement(item) { return item }
        // 单查在途时来源映射可能刚补齐。该关系只有批查能用。
        guard !Task.isCancelled, !isPopped, hit.query == detailStatusQuery,
          try await hasStatusMapping(for: hit.query) else { return nil }
      }
      let mapped = try await apiService.mediaCardStatus(for: hit.query, refresh: !rejected).item
      guard let mapped else { return nil }
      if hit.isReplacement(mapped) { return mapped }
      discardRejectedItem()
      return nil
    } catch {
      if !(error is CancellationError) { Logger.warning("重新核对入库条目失败: \(error.localizedDescription)") }
      return nil
    }
  }

  private func cancelProgressLoad() {
    seriesProgressTask?.cancel()
    seriesProgressTask = nil
    seriesProgressLoadID = nil
    seriesProgressReloadPending = false
  }

  private func installPlaybackTarget(_ target: PlaybackTarget?) {
    if inAppPlaybackTarget != target {
      seriesPlayAction = nil
      episodeRowHint = nil
      seriesProgressDecided = false
      isPlayLabelReady = false
      moviePlayDecision = nil
      inAppPlaybackTarget = target
    }
    if let target { observePlaybackEnd(target) }
    else { playbackEndObservations.removeAll() }
    endPlayButtonPlaceholder()
  }

  // MARK: - 剧的观看进度

  /// 读观看进度：剧算「继续播放」和集列表默认的位置，电影算按钮上的已播放进度。
  /// `forceRefresh`：集列表、季列表和集索引都不用缓存（按下「播放」重试上次说明过原因的结论时）。
  /// `keepsDecision`：集索引变了以后的补读。刚读完的结论仍然有效，头部「播放」直接按它做、不等这次补读，
  /// 否则集索引每隔几秒变一次时，按下「播放」的用户会一轮轮跟着补读等下去。
  private func startWatchProgressLoad(
    _ target: PlaybackTarget, forceRefresh: Bool = false, keepsDecision: Bool = false, locating: Bool = false,
    refreshingVisibleProgress: Bool = false, cardHit: CardHit? = nil
  ) {
    // 只打断还在读的那次。读完的不标取消：`playFromHeader` 靠它分辨“读到一半被取代”和“读完了没读到”。
    if seriesProgressLoadID != nil { seriesProgressTask?.cancel() }
    // 这次读取在现在开始，读的就是最新的集索引：之前攒下的补读不用再做。
    seriesProgressReloadPending = false
    incompleteProgressSources.removeAll()
    // 重读期间上次的结论可能已经过时（刚播完、从别的 App 回来）：按钮照常显示上次的，头部「播放」等这次读完（见 `playFromHeader`）。
    if !keepsDecision { seriesProgressDecided = false }
    headerSelectionFrozen = false
    let id = UUID()
    seriesProgressLoadID = id
    #if TESTING
      seriesProgressLoadCountForTesting += 1
    #endif
    seriesProgressTask = Task { [weak self] in
      guard let self else { return nil }
      let snapshot = self.apiService.sessionSnapshot()
      // 没找到可播文件时仍可继续查库。只有明确否定原条目时才撤回它的入库状态。
      var rejectedMovie = false
      @MainActor func read(_ current: PlaybackTarget, locating: Bool) async -> PlaybackTarget? {
        switch self.detail.type {
        case "电视剧":
          return await self.loadSeriesProgress(
            current, forceRefresh: forceRefresh, locating: locating, loadID: id,
            refreshingVisibleProgress: refreshingVisibleProgress)
        case "电影":
          rejectedMovie = false
          let resume = refreshingVisibleProgress && self.movieWatchState?.resumes == true ? self.moviePlayDecision?.target.movieFile : nil
          return await self.loadMovieProgress(current, locating: locating, loadID: id, resuming: resume, verifying: cardHit != nil) {
            rejectedMovie = true
          }
        default: return current
        }
      }
      var resolved = await read(target, locating: locating)
      // 与首屏共用同一次进度读取。快速按下播放也会等到替换后的目标，补查结果不再触发补查。
      if resolved == nil, let cardHit,
        self.seriesProgressLoadID == id, !Task.isCancelled,
        self.apiService.isSessionUnchanged(from: snapshot) {
        let rejected = self.detail.type != "电影" || rejectedMovie
        let replacement = await self.refreshMissingCardItem(cardHit, rejected: rejected)
        guard !Task.isCancelled, self.seriesProgressLoadID == id, !self.isPopped,
          self.apiService.isSessionUnchanged(from: snapshot), self.detailStatusQuery == cardHit.query,
          self.apiService.playbackAvailability.offers(mediaType: self.detail.type)
        else { return nil }
        self.applyCardRecheck(cardHit, replacement: replacement, rejected: rejected, progressID: id)
        let ref = replacement?.bound(in: cardHit.catalog)
        if self.detail.type == "电视剧" { self.episodePlayback = EpisodePlaybackSource(libraryItem: ref) }
        if let ref {
          let next = PlaybackTarget.libraryItem(
            itemID: ref.itemID, expected: LibraryItemExpectation(media: self.detail), owner: ref.server, origin: ref.origin)
          if self.inAppPlaybackTarget != nil { self.installPlaybackTarget(next) }
          resolved = await read(next, locating: true)
        }
      }
      guard self.seriesProgressLoadID == id else { return nil }
      self.seriesProgressLoadID = nil
      if rejectedMovie, !Task.isCancelled, self.apiService.isSessionUnchanged(from: snapshot) {
        self.withdrawRejectedMovieItem()
      }
      if resolved == nil && (locating || cardHit != nil) {
        if !Task.isCancelled && self.apiService.isSessionUnchanged(from: snapshot) {
          if self.detail.type != "电影" || rejectedMovie { self.acceptFavoriteReplacement(nil) }
          self.installPlaybackTarget(nil)
        }
        return nil
      }
      let resolvedTarget = resolved ?? target
      guard !Task.isCancelled, self.inAppPlaybackTarget == resolvedTarget else { return nil }
      // 和读出的结论在同一轮主线程里写上，按钮只变一次。
      if !self.isPlayLabelReady { self.isPlayLabelReady = true }
      if self.seriesProgressReloadPending {
        self.startWatchProgressLoad(resolvedTarget, keepsDecision: self.seriesProgressDecided, refreshingVisibleProgress: true)
      }
      return resolvedTarget
    }
  }

  /// 集索引变了（试看等入库时每隔几秒强制重读一次）：正在读的那次不打断，读完再按新的集索引重算一次。
  /// 每次都取消重来的话，通知比一次读取来得勤时「继续播放」一直算不完，头部「播放」也一直等着。
  /// 空闲时马上重算，同样保留刚读完的结论：通知每隔几秒来一次，不能每次都让头部「播放」重新等。
  private func reloadProgressAfterIndexChange(_ target: PlaybackTarget) {
    if case .play(let decision)? = seriesPlayAction?.action, let destination = decision.destination,
      !apiService.sessionScope.playbackCoordinator.isCurrentDestination(destination)
    {
      // 换服后旧整剧 ID 也可能撞号。只按作品外部编号重找，重读期间再次按下会等新结论。
      episodePlayback = EpisodePlaybackSource(libraryItem: nil)
      seriesPlayAction = nil
      startWatchProgressLoad(target)
    } else if seriesProgressLoadID != nil {
      seriesProgressReloadPending = true
    } else {
      startWatchProgressLoad(target, keepsDecision: seriesProgressDecided, refreshingVisibleProgress: true)
    }
  }

  private func loadMovieProgress(
    _ target: PlaybackTarget, locating: Bool, loadID: UUID, resuming: MovieFileTarget?, verifying: Bool,
    onRejected: () -> Void
  ) async -> PlaybackTarget? {
    let snapshot = apiService.sessionSnapshot()
    let coordinator = apiService.sessionScope.playbackCoordinator
    let hadTarget = locating && inAppPlaybackTarget == target
    let previous = hadTarget ? moviePlayDecision : nil
    let isCurrent = { [weak self] in
      guard let self else { return false }
      return !self.isPopped && self.seriesProgressLoadID == loadID && self.seriesProgressTask?.isCancelled == false
        && self.apiService.isSessionUnchanged(from: snapshot)
    }
    var missing = false
    let decision = await coordinator.movieSelection(for: target, resuming: resuming, onDiscOnly: { [weak self] ref in
      guard let self, isCurrent() else { return }
      self.movieDiscSearchTarget = ref.map {
        .libraryItem(itemID: $0.itemID, expected: LibraryItemExpectation(media: self.detail), owner: $0.server, origin: $0.origin)
      }
    }, onRejected: {
      guard isCurrent(), let ref = target.libraryItemRef else { return }
      self.rejectMovieLibraryItem(ref)
      onRejected()
    }, onAvailability: { [weak self] availability in
      guard let self, isCurrent(), locating || verifying else { return }
      switch availability {
      case .available, .retryable:
        if locating { self.installPlaybackTarget(target) }
      case .unavailable: missing = true
      case .rechecking:
        guard locating else { return }
        // 目录重算只撤回临时开放的入口，已经确认过的同一目标仍可用。
        self.seriesProgressDecided = false
        if hadTarget, (try? coordinator.checkLibraryTarget(target)) != nil {
          self.moviePlayDecision = previous
        } else {
          self.installPlaybackTarget(nil)
          self.showsPlayButtonPlaceholder = true
        }
      }
    }, onReplacement: { [weak self] replacement in
      guard let self, isCurrent() else { return }
      self.confirmMovieFromProgress(replacement, loadID: loadID)
      self.acceptFavoriteReplacement(replacement)
    }, onDecision: { [weak self] choice in
      guard let self, isCurrent(), self.inAppPlaybackTarget == target, !self.headerSelectionFrozen else { return false }
      self.moviePlayDecision = choice
      self.seriesProgressDecided = true
      if !self.isPlayLabelReady { self.isPlayLabelReady = true }
      return true
    })
    if isCurrent(), decision != nil || movieDiscSearchTarget != nil {
      confirmMovieFromProgress(movieLibraryItem ?? target.libraryItemRef, loadID: loadID)
    }
    if missing { return nil }
    guard !Task.isCancelled, isCurrent(), inAppPlaybackTarget == target else { return target }
    let final = decision ?? previous
    if moviePlayDecision != final { moviePlayDecision = final }
    seriesProgressDecided = true
    return target
  }

  func freezeHeaderSelection() {
    headerSelectionFrozen = true
    // 尚未定下首选或第一份文件时必须等它读完，已经定下后剩下的只有后台查询。
    if seriesProgressDecided, seriesProgressLoadID != nil { seriesProgressTask?.cancel() }
  }

  // MARK: - 电影的播放选项

  func movieFileOptions(onUpdate: (@MainActor (MovieFileList) -> Void)? = nil) async -> MovieFileList? {
    guard let inAppPlaybackTarget else { return nil }
    freezeHeaderSelection()
    let snapshot = apiService.sessionSnapshot()
    let isCurrent = { [weak self] in
      guard let self else { return false }
      return !Task.isCancelled && !self.isPopped && self.apiService.isSessionUnchanged(from: snapshot)
        && self.inAppPlaybackTarget == inAppPlaybackTarget
    }
    let result = await apiService.sessionScope.playbackCoordinator.movieFileOptions(
      for: inAppPlaybackTarget, workTMDBID: MediaIdentifier.validNumericIdentifier(detail.tmdb_id),
      originalLanguage: detail.original_language, header: moviePlayDecision?.target.movieFile
    ) { list in
      if isCurrent() { onUpdate?(list) }
    }
    return isCurrent() ? result : nil
  }

  /// 只有可识别的电影才能保存首选。确认期间首选已被改动时不能覆盖另一份文件。
  var movieFilePreferenceWriter: ((MovieFile?, MovieFilePreference?) -> Bool)? {
    guard case .libraryItem(_, let expected, _, _) = inAppPlaybackTarget,
      expected.kind == .movie, !expected.externalIDs.isEmpty, apiService.accountData.hasPreferenceAccount
    else { return nil }
    return { [weak self, target = inAppPlaybackTarget] file, previous in
      guard let self, self.inAppPlaybackTarget == target else { return false }
      let memory = MovieFileMemory(data: self.apiService.accountData)
      guard memory.preferredFile(for: expected) == previous else { return false }
      guard let file else { return memory.setPreferred(nil, for: expected) }
      guard let preference = file.preference,
        self.apiService.sessionScope.playbackCoordinator.isCurrentDestination(file.destination) else { return false }
      return memory.setPreferred(preference, for: expected)
    }
  }

  /// 面板里按下「播放」：播面板上显示的那一份。什么都没改时，它播不了仍可照常找别的文件。
  func playMovie(_ choice: MoviePlaybackSheet.Choice?) {
    guard let target = inAppPlaybackTarget else { return }
    guard let choice, case .libraryItem(_, let expected, _, _) = target else {
      playFromHeader(target)
      return
    }
    let movie = choice.file.target(expected: expected, pick: choice.pick)
    apiService.sessionScope.playbackCoordinator.play(.movieFile(movie, fallback: choice.allowsFallback ? target : nil), media: detail)
  }

  /// 播放结束、进度写回发完后重读（见 `PlaybackCoordinator.watchStateUpdates`）。播的是别的片时不动。
  /// 播放器一关（`watchStateChanging`）就先作废旧的「继续播放」结论：写回发完前按「播放」也等新结论（见 `playFromHeader`）。
  private func observePlaybackEnd(_ target: PlaybackTarget) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    let concerns = { [weak self] (change: WatchStateChange) -> Bool in
      guard let self, self.inAppPlaybackTarget == target else { return false }
      return change.concerns(tmdbID: MediaIdentifier.validNumericIdentifier(self.detail.tmdb_id), itemID: target.itemID)
    }
    playbackEndObservations.removeAll()
    if detail.type == "电影" {
      apiService.accountData.changes(for: [.movieFileMemory])
        .sink { [weak self] _ in
          guard let self, self.inAppPlaybackTarget == target else { return }
          self.startWatchProgressLoad(target)
        }
        .store(in: &playbackEndObservations)
    }
    coordinator.watchStateChanging
      .sink { [weak self] change in
        guard concerns(change), let self else { return }
        // 播放前开始的那次读取晚到时会把旧结论写回来：一并取消，等写回发完后的重读。
        self.seriesProgressTask?.cancel()
        self.seriesProgressDecided = false
      }
      .store(in: &playbackEndObservations)
    coordinator.watchStateUpdates
      .sink { [weak self] change in
        guard concerns(change), let self else { return }
        self.startWatchProgressLoad(target, refreshingVisibleProgress: change == .unknown)
      }
      .store(in: &playbackEndObservations)
    // 集索引重建了（起播后台核对出新的整理记录、集列表行强制重查）：集卡片会跟着变，「继续播放」也按新的集索引重算。
    coordinator.continuationInvalidations
      .sink { [weak self] change in
        guard let self, self.inAppPlaybackTarget == target, self.detail.type == "电视剧",
          self.detail.tmdb_id == change.series else { return }
        if !change.incompleteSources.isEmpty {
          if self.seriesProgressLoadID != nil { self.incompleteProgressSources.formUnion(change.incompleteSources) }
          guard case .play(let action)? = self.seriesPlayAction?.action, let source = action.destination,
            change.incompleteSources.contains(source) else {
            self.reloadProgressAfterIndexChange(target)
            return
          }
        }
        self.seriesPlayAction = nil
        self.episodeRowHint = nil
        self.startWatchProgressLoad(target)
      }
      .store(in: &playbackEndObservations)
    coordinator.evidenceUpdates.merge(with: coordinator.episodeIndexRefreshes)
      .sink { [weak self] tmdbID in
        guard let self, self.inAppPlaybackTarget == target,
          tmdbID == MediaIdentifier.validNumericIdentifier(self.detail.tmdb_id)
        else { return }
        self.reloadProgressAfterIndexChange(target)
      }
      .store(in: &playbackEndObservations)
  }

  /// 读这部剧的观看进度，算出「继续播放」和集列表默认的位置。读不到时保留上次的结果。
  /// 「这份文件是哪一集」只认集索引，按下做什么见 `SeriesContinuation.choose`。
  private func loadSeriesProgress(
    _ originalTarget: PlaybackTarget, forceRefresh: Bool, locating: Bool, loadID: UUID, refreshingVisibleProgress: Bool
  ) async -> PlaybackTarget? {
    var missing = false
    var target = originalTarget
    let snapshot = apiService.sessionSnapshot()
    let coordinator = apiService.sessionScope.playbackCoordinator
    let hadTarget = inAppPlaybackTarget == target
    let previousAction = seriesPlayAction
    let previousHint = episodeRowHint
    let previousDecided = seriesProgressDecided
    let visibleSource: PlaybackServer.Destination?
    if refreshingVisibleProgress, previousAction?.continuesSeries == true, case .play(let play)? = previousAction?.action {
      visibleSource = play.destination
    } else {
      visibleSource = nil
    }
    func previousActionIsCurrent() -> Bool {
      guard case .play(let play)? = previousAction?.action else { return true }
      if let destination = play.destination, !coordinator.isCurrentDestination(destination) { return false }
      if case .episode(let queued, _) = play, let remembered = queued.rememberedDestination {
        return coordinator.isCurrentDestination(remembered)
      }
      return true
    }
    // 每次 await 之后复核：没被取消、账号没变、还是这个播放目标，才写回。
    let isCurrent = { [weak self] in
      guard let self else { return false }
      return !Task.isCancelled && !self.isPopped && self.seriesProgressLoadID == loadID
        && self.apiService.isSessionUnchanged(from: snapshot) && self.inAppPlaybackTarget == target
    }
    let selectable = MediaDetailEpisodeSeasons.selectable(detail.season_info ?? []).compactMap(\.season_number)
    let context = episodePlayback?.context(media: detail, episodeGroup: nil, seasons: selectable)
    // TMDB 来源的剧：一次判断用一次服务器读取，观看记录和那台的集索引出自同一批集；MoviePilot 的集列表、季列表
    // 这次判断里每个只读一次，和集索引共用（见 `seriesContinuation`）。
    let tmdbContext = MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil ? context : nil
    var continuation: EpisodeResolver.SeriesContinuationRead?
    var prefetched: (lists: ContinuationSeasons, reads: SeasonListReads)?
    defer { prefetched?.reads.finish() }
    func choose(
      _ progress: EpisodeResolver.SeriesProgress, _ lookups: [ServerEpisodeLookup], _ provisional: Bool
    ) async throws -> SeriesContinuation.Choice? {
      guard isCurrent(), let (lists, reads) = prefetched else { throw CancellationError() }
      // 两次判断沿用已完成和在途的季读取，只有缺少影响决策的季才补读。
      var unread = Set(lists.known)
      let anchor = SeriesContinuation.anchorSeason(upNext: progress.upNext, lastWatched: progress.lastWatched, known: lists.known)
      while true {
        unread.subtract(reads.finished)
        let outcome = SeriesContinuation.decide(
          upNext: progress.upNext, lastWatched: progress.lastWatched, serverName: progress.serverName, lookups: lookups,
          seasons: reads.seasons, unread: unread, knownSeasons: lists.known, catalogComplete: lists.catalogComplete,
          orderedWatch: progress.orderedWatch)
        switch outcome {
        case .decided(let choice): return choice
        case .needs(let wanted):
          if wanted.isDisjoint(with: reads.inFlight) {
            // 观看记录换到另一季时，先核对那一季。临时结论只读直接相关的季，给后到的进度留一半额度。
            let nearby = SeriesContinuation.seasonsToReadFirst(
              upNext: progress.upNext, lastWatched: progress.lastWatched, known: lists.known)
            reads.start(nearby.filter(wanted.contains), reserving: provisional ? Self.continuationSeasonReadLimit / 2 : 0)
            if wanted.isDisjoint(with: reads.inFlight) {
              if provisional { return nil }
              reads.start(SeriesContinuation.readingOrder(wanted, near: anchor))
            }
          }
          if reads.inFlight.isEmpty {
            unread = []
            continue
          }
          guard await reads.next(), isCurrent() else { throw CancellationError() }
        }
      }
    }
    if let tmdbContext {
      continuation = await coordinator.seriesContinuation(
        tmdbContext, forceRefresh: forceRefresh, visibleSource: visibleSource,
        onAvailability: { state in
          guard !Task.isCancelled, !self.isPopped, self.seriesProgressLoadID == loadID,
            self.episodePlayback != nil, self.apiService.isSessionUnchanged(from: snapshot) else { return }
          switch state {
          case .available(let found):
            if (try? coordinator.checkLibraryTarget(target)) == nil {
              // 原服务器已换。入库编号和归属必须一起换成新目录里核实过的整剧副本。
              guard let found, case .server(let destination) = found.origin,
                coordinator.isCurrentDestination(destination) else {
                self.installPlaybackTarget(nil)
                return
              }
              self.episodePlayback = EpisodePlaybackSource(libraryItem: found)
              target = .libraryItem(
                itemID: found.itemID, expected: tmdbContext.expected, owner: found.server, origin: found.origin)
            }
            if self.inAppPlaybackTarget != target { self.installPlaybackTarget(target) }
          case .retryable:
            if (try? coordinator.checkLibraryTarget(target)) == nil {
              self.installPlaybackTarget(nil)
            } else if self.inAppPlaybackTarget != target {
              self.installPlaybackTarget(target)
            }
          case .unavailable:
            missing = true
          case .rechecking:
            // 撤回本轮临时结论。原入口和进度来源均未换服时，保留重读前的显示和可用状态。
            if hadTarget, target == originalTarget, (try? coordinator.checkLibraryTarget(target)) != nil {
              let keep = previousActionIsCurrent()
              self.seriesPlayAction = keep ? previousAction : nil
              self.episodeRowHint = keep ? previousHint : nil
              self.seriesProgressDecided = keep && previousDecided
            } else {
              self.installPlaybackTarget(nil)
              if locating { self.showsPlayButtonPlaceholder = true }
            }
          }
        },
        onDecision: { decision in
          guard isCurrent(), !self.incompleteProgressSources.contains(decision.progress.destination),
            !self.headerSelectionFrozen || !self.seriesProgressDecided else { return false }
          self.publishSeriesProgress(
            decision.progress, tmdbContext: tmdbContext, continuation: decision, lists: prefetched?.lists)
          self.isPlayLabelReady = true
          return !self.headerSelectionFrozen
        }, orderHistory: { history in
          guard isCurrent(), let (lists, reads) = prefetched else { throw CancellationError() }
          // 先复用已读集表，再读有观看记录的季和默认首季。跨季重排仍缺位置时，沿用原有的就近顺序和预读额度。
          let regular = Set(lists.known.filter { $0 > 0 })
          var related = Set(history.files.values.compactMap { $0.file.seasonNumber }).intersection(regular)
          if let first = regular.min() { related.insert(first) }
          let reserve = Self.continuationSeasonReadLimit / 2
          while true {
            var incomplete = false
            let reached = history.resolve(in: .init(reads.seasons)) { incomplete = true }
            // 完整读过正片目录后，已下架或只归入特别篇的其他记录不再影响可定位的观看位置。
            if !incomplete || (lists.catalogComplete && regular.isSubset(of: reads.seasons.map(\.number))) {
              return reached
            }
            if !related.isEmpty {
              reads.start(related.sorted(), reserving: reserve)
              related.removeAll()
            }
            if reads.inFlight.isEmpty {
              let remaining = regular.subtracting(reads.finished)
              guard let next = SeriesContinuation.readingOrder(remaining, near: history.original.seasonNumber).first else { return nil }
              reads.start([next], reserving: reserve)
              if reads.inFlight.isEmpty { return nil }
            }
            guard await reads.next(), isCurrent() else { throw CancellationError() }
          }
        }, choose: choose
      ) { progress, moviePilot in
        prefetched?.reads.finish()
        let lists = await self.moviePilotSeasonCatalog(tmdbID: tmdbContext.tmdbID, reads: moviePilot)
        guard isCurrent() else { return }
        if let catalog = lists.catalog, self.episodeSeasons != catalog { self.episodeSeasons = catalog }
        let reads = SeasonListReads(budget: Self.continuationSeasonReadLimit) { number in
          let list = (try? await moviePilot.seasonList(EpisodeListKey(episodeGroup: nil, season: number))) ?? []
          return list.isEmpty ? nil : SeriesContinuation.Season(number: number, episodes: MoviePilotEpisode.list(list, season: number))
        }
        reads.start(
          SeriesContinuation.seasonsToReadFirst(upNext: progress.upNext, lastWatched: progress.lastWatched, known: lists.known)
            .filter(lists.known.contains))
        prefetched = (lists, reads)
      }
    }
    if let replacement = continuation?.replacement, isCurrent() { acceptFavoriteReplacement(replacement) }
    let read = tmdbContext == nil
      ? await coordinator.seriesProgress(for: target, context: context, onMissing: { missing = true }) : continuation?.progress
    if let progress = read, isCurrent(), !incompleteProgressSources.contains(progress.destination),
      !headerSelectionFrozen || !seriesProgressDecided {
      publishSeriesProgress(progress, tmdbContext: tmdbContext, continuation: continuation, lists: prefetched?.lists)
    }
    return missing ? nil : target
  }

  private func publishSeriesProgress(
    _ progress: EpisodeResolver.SeriesProgress, tmdbContext: EpisodePlaybackContext?,
    continuation: EpisodeResolver.SeriesContinuationRead?, lists: ContinuationSeasons?
  ) {
    let latestSeason = progress.latestSeason.map { EpisodeRowHint(season: $0) }

    /// 写下结论：按钮做什么、集列表停在哪。之后头部的「播放」按它做（见 `playFromHeader`）。
    func publish(_ action: SeriesPlayAction?, _ hint: EpisodeRowHint?) {
      seriesPlayAction = action
      episodeRowHint = hint
      seriesProgressDecided = true
    }
    func hint(_ episode: MoviePilotEpisode) -> EpisodeRowHint {
      EpisodeRowHint(season: episode.seasonNumber, tmdbEpisodeID: episode.tmdbEpisodeID, episodeNumber: episode.episodeNumber)
    }
    /// 播服务器上的这份。`season`/`episode` 是按钮上写的季号集号（缺一个就不写集号），`hint` 是集列表停的位置。
    /// TMDB 来源的剧带着判断的依据（`judgement`）：起播时复核不过就不原样播（见 `PlaybackTarget.seriesFile`）。
    func playServerFile(
      _ file: ServerMediaItem, resumes: Bool, season: Int? = nil, episode: Int? = nil, hint: EpisodeRowHint? = nil,
      judgement: EpisodeFileJudgement? = nil, matched: MoviePilotEpisode? = nil
    ) {
      let target: PlaybackTarget =
        judgement.flatMap { judgement in
          tmdbContext.map {
            .seriesFile(
              serverName: progress.serverName, judgement: judgement, tmdbID: $0.tmdbID,
              destination: progress.destination, episode: matched)
          }
        } ?? .serverItem(
          serverName: progress.serverName, itemID: file.id, destination: progress.destination, fileOnly: true)
      publish(
        SeriesPlayAction.labeled(.play(target), resumeFile: resumes ? file : nil, season: season, episode: episode),
        hint ?? latestSeason)
    }

    // 详情页不是 TMDB 来源（豆瓣、Bangumi）：没有集列表可对（集列表行也不显示），按服务器的观看记录播，写服务器上的集号。
    guard let context = tmdbContext else {
      if let upNext = progress.upNext {
        let file = upNext.episode
        playServerFile(
          file, resumes: upNext.resumes, season: file.seasonNumber, episode: file.episodeNumber,
          hint: file.seasonNumber.map { EpisodeRowHint(season: $0, episodeNumber: file.episodeNumber) })
      } else {
        publish(nil, latestSeason)
      }
      return
    }
    guard let continuation, let lists else { return }
    let loaded = continuation.lookups
    let choice = continuation.choice
    func explain(_ message: String) {
      publish(SeriesPlayAction(title: "播放", accessibilityLabel: "播放", action: .explain(message)), latestSeason)
    }
    // 按服务器上的这份播时，起播前复核要的依据，从观看记录那台的集索引取（它怎么确认的、核对日期用哪天）。
    let ownIndex = loaded.lazy.compactMap { lookup -> ServerEpisodeIndex? in
      if case .loaded(let index) = lookup, index.serverName == progress.serverName { return index }
      return nil
    }.first
    func judgement(_ file: ServerMediaItem, as episode: MoviePilotEpisode?) -> EpisodeFileJudgement {
      ownIndex?.judgement(of: file, as: episode?.tmdbEpisodeID)
        ?? EpisodeFileJudgement(file: file, tmdbEpisodeID: episode?.tmdbEpisodeID)
    }
    // 播放器里接着播下一集的季顺序用同一份季目录（集列表行显示的季）。
    let queueContext = episodePlayback?.context(
      media: detail, episodeGroup: nil, seasons: lists.catalog?.compactMap(\.season_number) ?? context.seasons) ?? context
    func queued(
      _ episode: MoviePilotEpisode, _ season: [MoviePilotEpisode], resumeFile: ServerMediaItem?, previouslyCovered: Set<Int> = []
    ) -> PlaybackTarget {
      // 记忆可能来自另一台服务器。起播再按当前身份核实，不把它当成旧进度所属服务器上的文件。
      let remembered = episode.tmdbEpisodeID.flatMap { EpisodeAvailability.rememberedFile($0, lookups: loaded) }
      let confirmed = EpisodeAvailability.resolve(episode, lookups: loaded).isPlayable
        ? EpisodeAvailability.serverFile(episode, lookups: loaded) : nil
      var queued = QueuedEpisode(
        context: queueContext, episode: episode, seasonEpisodes: season,
        preferredFile: remembered == nil ? resumeFile.map { ServerFileRef(server: progress.serverName, itemID: $0.id) } : nil,
        availableDestination: confirmed.flatMap { continuation.destinations[$0.server] },
        continuationDestination: progress.destination,
        rememberedDestination: remembered.flatMap { continuation.destinations[$0.server] },
        previouslyCovered: previouslyCovered)
      if remembered == nil, let target = continuation.originalFile, let file = target.file,
        target.tmdbEpisodeID == episode.tmdbEpisodeID, resumeFile == nil || resumeFile?.id == file.id {
        queued.preferredFile = ServerFileRef(server: progress.serverName, itemID: file.id)
        queued.intent = .originalFile(target)
      }
      return .episode(queued, accepting: .consistentNumberMatches)
    }
    func selectedProgress(_ episode: MoviePilotEpisode) -> ServerMediaItem? {
      guard let id = episode.tmdbEpisodeID,
        let selected = EpisodeAvailability.rememberedFile(id, lookups: loaded)?.item, selected.watchState.resumes
      else { return nil }
      return selected
    }
    switch choice {
    case .play(let episode, let season, let resumeFile, let covered):
      let resumeFile = selectedProgress(episode) ?? resumeFile
      publish(
        SeriesPlayAction.labeled(
          .play(queued(episode, season, resumeFile: resumeFile, previouslyCovered: covered)), resumeFile: resumeFile,
          season: episode.seasonNumber, episode: episode.episodeNumber),
        hint(episode))
    case .start(let episode, let season):
      if let resume = selectedProgress(episode) {
        publish(SeriesPlayAction.labeled(
          .play(queued(episode, season, resumeFile: resume)), resumeFile: resume,
          season: episode.seasonNumber, episode: episode.episodeNumber), hint(episode))
        return
      }
      // 没看过或全看完：按钮是普通的「播放」，集列表停在服务器上最新的一季。
      publish(
        SeriesPlayAction(title: "播放", accessibilityLabel: "播放", action: .play(queued(episode, season, resumeFile: nil))),
        latestSeason ?? EpisodeRowHint(season: episode.seasonNumber))
    case .openPanel(let episode):
      let spoken = SeriesPlayAction.title(resumes: false, season: episode.seasonNumber, episode: episode.episodeNumber)
      let text = SeriesPlayAction.episodeText(season: episode.seasonNumber, episode: episode.episodeNumber) ?? spoken
      publish(SeriesPlayAction(title: text, accessibilityLabel: spoken, action: .openEpisode), hint(episode))
    case .playServerFile(let file, let resumes, let episode?):
      // 对上了集列表里的这一集，但起播不会试这份（那一集另有确定的文件）：照常播这份，按钮写那一集的集号。
      playServerFile(
        file, resumes: resumes, season: episode.seasonNumber, episode: episode.episodeNumber, hint: hint(episode),
        judgement: judgement(file, as: episode), matched: episode)
    case .playServerFile(let file, let resumes, nil):
      // 对不到集列表（认不出、集列表还没有、读不到），没有反证：照常播，按钮不写集号，不以集列表里某一集的名义播。
      playServerFile(file, resumes: resumes, judgement: judgement(file, as: nil))
    case .explain(.fileContradicted(let file)):
      let name = SeriesPlayAction.episodeText(season: file.seasonNumber, episode: file.episodeNumber).map { "「\($0)」" } ?? ""
      explain("媒体服务器上\(name)和集列表对不上（播出日期、单集编号或外部编号），没法确定是哪一集，请在集列表里选择要播的集")
    case .explain(.seasonListUnreadable):
      explain("有一季的集列表没读到，暂时没法确定接着看哪一集，请稍后再试，或在集列表里选择要播的集")
    case .explain(.nextUnknown):
      explain("看完的那一集对不上集列表，没法确定下一集，请在集列表里选择要播的集")
    case .explain(.episodesUnreadable):
      explain("读不到媒体服务器上这部剧的集，暂时没法确定下一集，请稍后再试，或在集列表里选择要播的集")
    case nil:
      // MoviePilot 的集列表一集都没读到，服务器上也没有接着看的那份：没法确定从哪一集开始。
      explain("读不到 MoviePilot 的集列表，暂时没法确定从哪一集开始，请稍后再试")
    }
  }

  /// 「继续播放」一次判断最多读几季集列表：季很多的剧（几十上百季）不一下子全读，不给 MoviePilot 和 TMDB 一次压上
  /// 几百个请求。剧的季数在这以内时，最坏也只是和全部读完一样。
  static let continuationSeasonReadLimit = 20

  private typealias ContinuationSeasons = (known: [Int], catalogComplete: Bool, catalog: [TmdbSeason]?)

  /// MoviePilot 集列表（默认顺序）应有的季：季号取 MoviePilot 给的全部季（含新出的季和特别篇，和集索引用的一样），
  /// 并上详情里的季（`known`，不含一集都还没有的季）；季列表本身没读到时 `catalogComplete` 为 false。
  private func moviePilotSeasonCatalog(tmdbID: Int, reads: MoviePilotReads) async
    -> ContinuationSeasons
  {
    let media = MediaInfo(
      tmdb_id: tmdbID, source: "themoviedb", media_id: String(tmdbID), title: detail.title, type: "电视剧",
      season_info: detail.season_info)
    let all = try? await reads.seasons(episodeGroup: nil)
    let merged = MediaDetailEpisodeSeasons.catalog(all ?? [], media: media)
    // 和集列表行同一套完整性判断：没读到，或比详情说的季数少（MoviePilot 只给了一部分），都不算完整，
    // 最后一个已知季后面可能还有季；这时不交给集列表行，它自己补读、显示重试。
    let catalogComplete = !(all ?? []).isEmpty && !MediaDetailEpisodeSeasons.needsLookup(merged, media: detail)
    let catalog = catalogComplete ? merged : nil
    // TMDB 已公布、但还一集都没有的季（`episode_count` 为 0）不算应有的季：它的集列表本来就是空的，不是没读到。
    // 只要有一处说有集（或没给集数）就照常读。
    let reported = (detail.season_info ?? []) + (all ?? [])
    var numbers = Set(merged.compactMap(\.season_number))
    numbers = numbers.filter { number in
      let counts = reported.filter { $0.season_number == number }.map(\.episode_count)
      return counts.isEmpty || counts.contains { $0 != 0 }
    }
    return (numbers.sorted(), catalogComplete, catalog)
  }

  /// 头部「播放」按下。电影播选定的那一份文件，还没定下时同样先等，读不到就按原入口播。
  /// 剧只按这一次读出的「继续播放」结论做（按集起播、打开那一集的面板、说明为什么没法播；
  /// 不是 TMDB 来源的详情页按服务器的观看记录播）：结论还没定下（第一次读、播完或回前台重读，按钮上可能还是上一次的）时
  /// 先显示「正在准备播放」等它定下。不能趁没定下按旧结论或整剧播放：整剧播放会按服务器的观看记录直接播，不核对单集。
  func playFromHeader(_ target: PlaybackTarget) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    if case .localDisc(let requested, _) = target {
      guard case .localDisc(let current, _)? = displayedPlaybackTarget, current.work == requested.work,
        Set(current.entries.map(\.root)) == Set(requested.entries.map(\.root)), let refreshed = current.target() else {
        coordinator.inform("蓝光原盘有变化，请重新选择")
        return
      }
      if let movieDiscSearchTarget {
        coordinator.findDisc(for: movieDiscSearchTarget, media: detail, inventory: current)
      } else {
        coordinator.play(refreshed, media: detail)
      }
      return
    }
    let isSeries = detail.type == "电视剧"
    // 上次的结论是说明原因（读不到、对不上）：情况可能已经变了，按下时重读一次再定，不只重复上次的说明。
    // 重读会同步清掉 seriesProgressDecided；清掉后必须走下面的等待路径，不能拿旧的 .explain 立即再弹一次。
    if seriesProgressDecided, case .explain? = seriesPlayAction?.action, inAppPlaybackTarget == target {
      startWatchProgressLoad(target, forceRefresh: true)
    }
    freezeHeaderSelection()
    if seriesProgressDecided {
      if let seriesPlayAction {
        performSeriesPlayAction(seriesPlayAction)
      } else {
        coordinator.play(moviePlayDecision?.target ?? target, media: detail)
      }
      return
    }
    coordinator.play(media: detail) { [weak self] in
      guard let self else { return nil }
      var retried = false
      var target = target
      while !Task.isCancelled, !self.isPopped, self.inAppPlaybackTarget == target,
        !self.seriesProgressDecided
      {
        // 失败重试或目录重算会创建新一轮读取，仍以本次点击等到的第一份可靠结论起播。
        self.freezeHeaderSelection()
        let loading = self.seriesProgressTask
        // 目录重算可能在同一轮核实了另一台服务器的整剧条目。只接受本次等待的读取交回的目标。
        if let resolved = await loading?.value { target = resolved }
        if Task.isCancelled || self.seriesProgressDecided || self.inAppPlaybackTarget != target { break }
        // 读到一半被新的一次重读取代了（播完重读、切了播放目标）：这次不算，等新的那次。
        if loading?.isCancelled == true, self.seriesProgressTask != loading { continue }
        // 这次读完了也没读到：再读一次，还读不到就不再等。集索引变了的补读也算这一次重试，
        // 否则读取一直失败、通知又一直来时会一轮轮等下去。
        if retried { break }
        retried = true
        if self.seriesProgressTask == loading {
          self.startWatchProgressLoad(target, refreshingVisibleProgress: true)
        }
      }
      guard !Task.isCancelled, !self.isPopped else { return nil }
      guard self.inAppPlaybackTarget == target else {
        if !isSeries, self.apiService.playbackAvailability.offers(mediaType: self.detail.type) {
          throw PlaybackError.server("播放目标已变化，请重新播放")
        }
        return nil
      }
      guard isSeries else { return self.moviePlayDecision?.target ?? target }
      guard self.seriesProgressDecided else {
        try self.apiService.sessionScope.playbackCoordinator.checkLibraryTarget(target)
        throw PlaybackError.episodeUnavailable("读不到这部剧在媒体服务器上的观看记录，没法确定接着看哪一集，请稍后再试，或在集列表里选择要播的集")
      }
      guard let action = self.seriesPlayAction else { return target }
      if case .play(let decided) = action.action { return decided }
      self.performSeriesPlayAction(action)
      return nil
    }
  }

  /// 「继续播放」按下：能播时起播，指向服务器上还没有的集时请集列表打开那一集的面板。
  private func performSeriesPlayAction(_ action: SeriesPlayAction) {
    switch action.action {
    case .play(let target):
      apiService.sessionScope.playbackCoordinator.play(target, media: detail)
    case .openEpisode:
      guard let hint = episodeRowHint else { return }
      episodePanelRequest = EpisodePanelRequest(hint: hint)
    case .explain(let message):
      apiService.sessionScope.playbackCoordinator.inform(message)
    }
  }

  /// 根据媒体的海报或背景图更新详情页背景
  private func setBackground() {
    let target = detail.imageURLs(using: apiService).backgroundTarget

    // 核心保护逻辑：只有当背景 URL 真正改变时才触发 @Published 更新。
    // 这能有效防止因为值相同但对象不同导致的 UI 重新闪烁刷新。
    if self.backgroundUrl != target.url || self.isUsingPosterAsBackdrop != target.isPoster {
      withAnimation(.easeInOut(duration: 0.8)) {
        if self.backgroundUrl != target.url {
          self.backgroundUrl = target.url
        }
        if self.isUsingPosterAsBackdrop != target.isPoster {
          self.isUsingPosterAsBackdrop = target.isPoster
        }
      }
    }
  }

  func refreshBackgroundForImageConfiguration() {
    setBackground()
  }

  // MARK: - 订阅操作（业务逻辑，由 View 层调用）

  /// 订阅状态（从 preloadTask 读取）
  var isSubscribed: Bool {
    preloadTask?.isSubscribed ?? false
  }

  /// 取消订阅状态标记
  @Published var isUnsubscribing = false
  private var headerSubscriptionTask: Task<Void, Never>?

  /// 查重和准备取消确认共用一次按下。同步占用，避免连续按下分别打开两个表单。
  func startHeaderSubscription(_ action: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
    guard !isPopped, !isUnsubscribing else { return nil }
    if let active = headerSubscriptionTask, !active.isCancelled { return nil }
    let task = Task { @MainActor in
      // 取消时已让出按钮，退出时不能再清掉下一次按下的任务。
      defer { if !Task.isCancelled { self.headerSubscriptionTask = nil } }
      guard !Task.isCancelled else { return }
      await action()
    }
    headerSubscriptionTask = task
    return task
  }

  func cancelHeaderSubscription() {
    headerSubscriptionTask?.cancel()
    headerSubscriptionTask = nil
  }

  /// 上一次取消订阅失败的具体原因。跳转被拒绝时要让用户去改服务器地址或反向代理，
  /// 不能只给一句通用失败提示；其余错误保持通用提示。
  @Published private(set) var unsubscribeFailureMessage: String?

  private var subscriptionHandoffStart: ContinuousClock.Instant?
  nonisolated static let subscriptionRefreshSeconds = 60

  /// 预加载任务引用（由 View 注入，共享识别结果和订阅状态）
  var preloadTask: MediaPreloadTask? {
    didSet {
      if oldValue !== preloadTask { subscriptionHandoffStart = nil }
      // 首次查到未订阅由详情本身查库。轮询、通知、手动取消都可能结束已有订阅。
      subscriptionObservation = preloadTask?.$isSubscribed
        .compactMap { $0 }.removeDuplicates().dropFirst()
        .sink { [weak self] subscribed in
          guard !subscribed, let self, !self.isPopped, self.detail.type == "电影",
            let identity = self.detail.identity else { return }
          var aliases: Set<MediaIdentity> = [identity]
          if let id = self.detail.tmdb_id { aliases.insert(.init(source: "themoviedb", mediaId: String(id))) }
          self.apiService.sessionScope.libraryContentChanged(.work(type: "movie", identities: aliases))
        }
    }
  }
  /// 从首页「最近添加」打开时那张卡在媒体服务器上的条目（见 `MediaInfo.libraryItemHint`）：入库查询查不到时用它播放。
  /// 只保留能核对归属的服务器条目编号。
  var libraryItemHint: MediaServerItemRef?
  /// 首页「最近添加」卡片带来的跳转快照（只在本机导航时带着）：详情页首帧先按它显示加载态，
  /// 等完整详情后的入库核对确认服务器和条目后才可点。
  private let libraryJumpSnapshot: LibraryJumpSnapshot?
  @Published private var libraryFavorite = SubscribeSeasonRequest.FavoriteSeries.lookup()

  private var cardDestination: PlaybackServer.Destination?

  /// 重新启用后即使服务器同名、条目同号，也不能把原卡片的收藏写到新目标。
  var libraryCardNeedsReopen: Bool {
    guard !isPopped, apiService.canUseFavorites, let cardDestination,
      let name = libraryJumpSnapshot?.server ?? routeMedia.libraryCardServer,
      apiService.usesMediaServer(name) else { return false }
    let coordinator = apiService.sessionScope.playbackCoordinator
    return coordinator.favoriteCatalog != nil && !coordinator.isCurrentDestination(cardDestination)
  }

  /// 仅替换查库中被明确否定的编号。播放首选、续播点和服务器响应顺序不决定收藏归属。
  private func acceptFavoriteReplacement(_ item: MediaServerItemRef?) {
    guard needsFavoriteLookup, routeMedia.libraryCardServer == nil else { return }
    updateLibraryFavorite(item, catalog: apiService.sessionScope.playbackCoordinator.favoriteCatalog)
  }

  private func cardSeriesItem(_ id: String) -> FavoriteTarget? {
    guard needsFavoriteLookup, routeMedia.type == "电视剧", detail.type == "电视剧",
      routeMedia.tmdb_id == detail.tmdb_id, routeMedia.nameRecognitionCheck?.isContradicted(by: detail) != true,
      let server = routeMedia.libraryCardServer,
      let owner = apiService.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: server),
      let target = FavoriteTarget(server: server, itemID: id, destination: cardDestination)?.bound(to: owner),
      apiService.canFavorite(target) else { return nil }
    return target
  }

  private var favoriteCardChild: FavoriteTarget? {
    guard case .child(let id) = routeMedia.librarySeriesHint else { return nil }
    return cardSeriesItem(id)
  }

  private func updateLibraryFavorite(_ item: MediaServerItemRef?, catalog: PlaybackServerCatalog?) {
    let found = FavoriteTarget(item, in: catalog)
    // 全局入库查询命中了别的副本时，仍需等来源卡片的整剧反查结束。
    if let child = favoriteCardChild, child.destination != found?.destination {
      libraryFavorite = .lookup(child: child)
      return
    }
    if libraryFavorite != .known(found) || libraryFavorite.target?.requestID != found?.requestID {
      libraryFavorite = .known(found)
    }
  }

  /// 收藏与标记都只认打开这部作品的原卡片和媒体服务器。
  private var libraryCardTarget: FavoriteTarget? {
    guard let card = libraryJumpSnapshot, routeMedia.tmdb_id == detail.tmdb_id, routeMedia.type == detail.type,
      routeMedia.libraryCardServer == nil || routeMedia.libraryCardServer == card.server else { return nil }
    let owner = apiService.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: card.server)
    let type = card.serverType ?? owner.map { MediaServerType(rawValue: $0.type.lowercased()) }
    return FavoriteTarget(server: card.server, itemID: card.itemID, serverType: type, destination: cardDestination)
  }

  /// 卡片快照优先。由单集打开整剧时不能拿单集编号收藏整剧，也不能跳到另一台服务器的副本。
  var favoriteTarget: FavoriteTarget? {
    guard apiService.canUseFavorites, routeMedia.nameRecognitionCheck?.isContradicted(by: detail) != true else { return nil }
    let candidate: FavoriteTarget?
    if libraryJumpSnapshot != nil {
      candidate = libraryCardTarget
    } else if case .confirmed(let parent) = routeMedia.librarySeriesHint {
      candidate = cardSeriesItem(parent)
    } else {
      candidate = libraryFavorite.target
    }
    guard let candidate, apiService.canFavorite(candidate),
      cardDestination == nil || cardDestination == candidate.destination,
      routeMedia.libraryCardServer == nil || routeMedia.libraryCardServer == candidate.server else { return nil }
    return candidate
  }

  /// 展开页可以接着查尚未返回的入库结果。来源卡片有自己的副本约束，不能改用其他服务器。
  var favoriteSeriesSource: SubscribeSeasonRequest.FavoriteSeries {
    if !apiService.canUseFavorites {
      guard let target = watchMarkTarget, target.kind == .series else { return .known(nil) }
      return .known(apiService.sessionScope.watchMarks.bound(target)?.item)
    }
    guard case .lookup = libraryFavorite, needsFavoriteLookup, detail.type == "电视剧",
      routeMedia.nameRecognitionCheck?.isContradicted(by: detail) != true else { return .known(favoriteTarget) }
    if let child = favoriteCardChild { return .lookup(child: child) }
    guard routeMedia.libraryCardServer == nil, cardDestination == nil else { return .known(favoriteTarget) }
    return .lookup(sourceSeason: sourceLookupSeason)
  }

  /// 旧版关闭播放后，订阅的入库检查不需要读服务器配置。只有展示标记入口时才补查归属。
  var watchMarkOwnerRequest: FavoriteTarget? {
    guard !apiService.canUseFavorites, apiService.canUseWatchMarks, inAppPlaybackTarget == nil,
      let item = libraryFavorite.target, item.destination == nil else { return nil }
    return item
  }

  func prepareWatchMarkOwner() async {
    guard let request = watchMarkOwnerRequest else { return }
    let snapshot = apiService.sessionSnapshot()
    let coordinator = apiService.sessionScope.playbackCoordinator
    guard let catalog = try? await coordinator.playbackServerCatalog(waitForConnections: false),
      !Task.isCancelled, !isPopped, apiService.isSessionUnchanged(from: snapshot),
      watchMarkOwnerRequest?.requestID == request.requestID, let server = catalog.server(named: request.server),
      let bound = request.bound(to: server) else { return }
    libraryFavorite = .known(bound)
  }

  /// 电影按当前实际选中的副本标记；没有选片时，沿用详情来源的条目和服务器约束。
  var watchMarkTarget: WatchMarkTarget? {
    guard routeMedia.nameRecognitionCheck?.isContradicted(by: detail) != true,
      detail.type == "电影" || detail.type == "电视剧" else { return nil }
    let kind: WatchMarkTarget.Kind = detail.type == "电影" ? .movie : .series
    func work(_ item: FavoriteTarget) -> WatchMarkTarget {
      .detail(item, kind: kind, media: detail)
    }
    if kind == .movie, let movie = moviePlayDecision?.target.movieFile {
      guard movie.localDisc == nil, let item = FavoriteTarget(server: movie.file.server, itemID: movie.file.itemID,
        destination: movie.destination) else { return nil }
      return work(item)
    }
    if let item = favoriteTarget { return work(item) }
    if !apiService.canUseFavorites, apiService.canUseWatchMarks, libraryJumpSnapshot == nil,
      routeMedia.libraryCardServer == nil, cardDestination == nil, inAppPlaybackTarget == nil,
      let item = libraryFavorite.target, item.destination != nil {
      return work(item)
    }
    if let card = libraryJumpSnapshot, let item = libraryCardTarget, let destination = item.destination {
      if card.isConfirmedByNavigation { return work(item) }
      // 按名称识别的旧版卡片必须和入库查询指向同一个实例、同一条目。
      if let found = libraryFavorite.target, found.destination == destination,
        card.matches(MediaServerItemRef(itemID: found.itemID, server: found.server)) { return work(item) }
      if inAppPlaybackTarget == nil { return nil }
    }
    guard case .libraryItem(let id, _, let owner, .server(let destination)) = inAppPlaybackTarget,
      let item = FavoriteTarget(server: owner, itemID: id, destination: destination),
      cardDestination == nil || cardDestination == destination,
      routeMedia.libraryCardServer == nil || routeMedia.libraryCardServer == owner else { return nil }
    return work(item)
  }

  /// 首屏和集行共用默认分季。只有单季剧需要再按媒体库分季决定标记范围。
  var heroWatchMarkTarget: WatchMarkTarget? {
    guard var target = watchMarkTarget else { return nil }
    guard target.kind == .series, MediaDetailEpisodeSeasons.tmdbID(for: detail) != nil,
      let identity = detail.identity, (detail.reportedSeasonCount ?? 1) <= 1 else { return target }
    let seasons = episodeSeasons ?? MediaDetailEpisodeSeasons.selectable(detail.season_info ?? [])
    if MediaDetailEpisodeSeasons.needsLookup(seasons, media: detail) {
      target.seriesScope = .lookup(
        .init(identity: identity, title: detail.title, year: detail.year, season: nil),
        expectsRegularSeason: detail.reportedSeasonCount == 1)
    } else if let number = MediaDetailEpisodeSeasons.only(seasons, media: detail)?.subscriptionSeason {
      target.seriesScope = .single(number)
    }
    return target
  }

  var showsFavoriteWhileLoading: Bool { libraryJumpSnapshot != nil }

  private var needsFavoriteLookup: Bool {
    guard detail.type == "电影" || detail.type == "电视剧" else { return false }
    if let card = libraryJumpSnapshot {
      return !apiService.canUseFavorites && apiService.canUseWatchMarks && !card.isConfirmedByNavigation
    }
    return apiService.canUseFavorites || apiService.canUseWatchMarks
  }

  /// 构建订阅请求对象（用于弹出 SubscribeSheet）
  func buildSubscribeRequest(season: Int? = nil) -> Subscribe {
    let identity = detail.identity
    // 已入库的电影显式洗版，和 Web 选「洗版」时发的一样；其他情况不传，让后端应用默认配置。
    let upgrades = offersMovieUpgrade
    return Subscribe(
      id: nil,
      name: detail.title ?? "",
      year: detail.year,
      type: detail.subscriptionRequestType,
      season: season,
      poster: detail.poster_path,
      state: "N",
      last_update: nil,
      tmdbid: MediaIdentifier.validNumericIdentifier(detail.tmdb_id)
        ?? preloadTask?.mappedMovieTarget(for: detail)?.tmdb_id,
      doubanid: detail.douban_id,
      bangumiid: detail.bangumi_id,
      anilistid: detail.anilist_id,
      media_source: identity?.source,
      media_id: identity?.mediaId,
      best_version: upgrades ? 1 : nil,
      best_version_full: upgrades ? 0 : nil,
      mediaid: detail.apiMediaId
    )
  }

  struct UnsubscribeConfirmation {
    let message: String
    let target: SubscriptionWriteTarget
    var subscriptionID: Int { target.id }
  }

  /// 取消当前媒体的订阅
  @discardableResult
  func cancelSubscription(confirmation: UnsubscribeConfirmation) async -> Bool {
    let snapshot = confirmation.target.snapshot
    guard !isPopped, apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType), apiService.isSessionUnchanged(from: snapshot),
      !isUnsubscribing else { return false }
    unsubscribeFailureMessage = nil
    isUnsubscribing = true
    defer { isUnsubscribing = false }

    let didCancel: Bool
    do {
      guard let success = try await apiService.withVerifiedSubscription(
        confirmation.target, isCurrent: { !isPopped }, perform: apiService.deleteSubscription
      ) else { return false }
      didCancel = success
    } catch is CancellationError {
      return false
    } catch {
      Logger.error("[MediaDetailViewModel] 取消订阅失败: \(error)")
      unsubscribeFailureMessage = APIError.failureText(error, fallback: SubscriptionCancelConfirmation.failureMessage)
      return false
    }
    guard apiService.isSessionUnchanged(from: snapshot) else { return false }

    // 刷新所有订阅状态（包括全局和分季）
    await refreshSubscriptionStatus(forceRefresh: true)
    guard apiService.isSessionUnchanged(from: snapshot) else { return false }

    if didCancel {
      // 通知首页刷新订阅列表
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    }
    // 远端已被其他入口删除时，刷新后的未订阅状态也视为收敛成功。
    return didCancel || preloadTask?.isSubscribed == false
  }

  /// 刷新订阅状态：同时更新全局订阅和分季订阅（preloadTask 是唯一数据源）
  @discardableResult
  func refreshSubscriptionStatus(forceRefresh: Bool = true) async -> Bool {
    // 页面已离场：不再刷新订阅与分季状态（保留下来的预载引用仍能摸到分季 ViewModel）。
    guard !isPopped else { return false }
    guard apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) else {
      preloadTask?.isSubscribed = false
      return true
    }

    // 完整详情和分季可能先后就绪。两者共用本次交接边界，最多回看一个页面刷新周期。
    let verifiedSince: ContinuousClock.Instant?
    if forceRefresh {
      verifiedSince = nil
    } else {
      let start = subscriptionHandoffStart ?? preloadTask?.takeSubscriptionHandoff() ?? .now
      subscriptionHandoffStart = start
      verifiedSince = max(start, .now - .seconds(Self.subscriptionRefreshSeconds))
    }

    // 使用 TaskGroup 或并发 Task 同时刷新全局和分季订阅
    var resultCount = 0
    var didRefreshAll = true
    await withTaskGroup(of: Bool.self) { group in
      // 刷新全局订阅状态
      if detail.canDirectlySubscribe {
        let detail = self.detail
        let preloadTask = self.preloadTask
        group.addTask {
          if let preloadTask {
            return await preloadTask.refreshDirectSubscription(
              for: detail, forceRefresh: forceRefresh, verifiedSince: verifiedSince)
          }
          do {
            _ = try await self.apiService.checkSubscription(
              media: detail,
              forceRefresh: forceRefresh, verifiedSince: verifiedSince
            )
            return true
          } catch {
            Logger.error("[MediaDetailViewModel] 刷新订阅状态失败: \(error)")
            return false
          }
        }
      }

      // 刷新分季订阅状态
      if let seasonVM = preloadTask?.seasonViewModel {
        group.addTask {
          await seasonVM.checkSubscriptionStatus(forceRefresh: forceRefresh, verifiedSince: verifiedSince)
        }
      }

      for await didRefresh in group {
        resultCount += 1
        didRefreshAll = didRefreshAll && didRefresh
      }
    }
    return resultCount > 0 && didRefreshAll
  }

  func prepareHeaderUnsubscribeConfirmation() async throws -> UnsubscribeConfirmation? {
    guard apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let detail = self.detail
    let mappedTarget = preloadTask?.mappedMovieTarget(for: detail)
    let target = try await apiService.fetchExactMovieSubscription(
      for: detail, mappedTo: mappedTarget ?? detail)
    try apiService.validateSessionSnapshot(snapshot)
    guard !isPopped, let target else { return nil }
    return UnsubscribeConfirmation(
      message: SubscriptionCancelConfirmation.headerMessage(for: detail), target: target)
  }
}

/// 详情页剧的「继续播放」按钮：标题写明从哪一集开始，按下起播。
/// 有集号时按钮只写「第 X 季第 Y 集」，看到一半时前面加已播放进度条。
struct SeriesPlayAction: Equatable {
  let title: String
  /// 看到一半时的已播放进度（0…1），画在播放图标后面；从头看的一集、或服务器没给时长时为 nil。
  var progress: Double? = nil
  /// 读屏用的完整说法（标题里有集号时省掉了「继续播放」「播放」）。
  var accessibilityLabel: String
  let action: Action
  /// 按观看记录续播或接下一集。普通「播放」无需等待上次先返回的服务器。
  var continuesSeries = false

  enum Action: Equatable {
    case play(PlaybackTarget)
    /// 下一集服务器上还没有：打开集列表里那一集的面板（能试看时在面板里试看），和按那张集卡片一样。
    case openEpisode
    /// 接着看的那份对不到集列表里的任何一集：说明原因，请用户在集列表里选。
    case explain(String)
  }

  /// 按钮的样子：有集号时只写集号「第 X 季第 Y 集」，没有时写「继续播放」「播放」；`resumeFile` 是接着看到一半的那份时
  /// 前面加它的已播放进度条。读屏念完整的「继续播放 第 X 季第 Y 集」「播放 第 X 季第 Y 集」。
  static func labeled(_ action: Action, resumeFile: ServerMediaItem?, season: Int?, episode: Int?) -> SeriesPlayAction {
    let progress = resumeFile?.watchState.fraction
    let spoken = title(resumes: resumeFile != nil, season: season, episode: episode)
    return SeriesPlayAction(
      title: episodeText(season: season, episode: episode) ?? spoken,
      progress: progress, accessibilityLabel: spoken, action: action, continuesSeries: true)
  }

  /// 「继续播放 第 2 季第 5 集」「播放 第 2 季第 6 集」；缺编号时只写「继续播放」「播放」。
  static func title(resumes: Bool, season: Int?, episode: Int?) -> String {
    let verb = resumes ? "继续播放" : "播放"
    guard let text = episodeText(season: season, episode: episode) else { return verb }
    return "\(verb) \(text)"
  }

  /// 「第 2 季第 5 集」「特别篇第 1 集」；缺编号时为 nil。媒体库页「继续观看」角标共用这一拼法。
  nonisolated static func episodeText(season: Int?, episode: Int?) -> String? {
    guard let season, let episode else { return nil }
    let seasonText = season == 0 ? "特别篇" : "第 \(season) 季"
    return "\(seasonText)第 \(episode) 集"
  }
}

/// 详情页集列表默认显示的季，和要停在哪一集（按 TMDB 单集编号找，没有时按集号）。
struct EpisodeRowHint: Equatable {
  let season: Int
  var tmdbEpisodeID: Int? = nil
  var episodeNumber: Int? = nil

  var pointsAtEpisode: Bool { tmdbEpisodeID != nil || episodeNumber != nil }

  func episode(in episodes: some Collection<MoviePilotEpisode>) -> MoviePilotEpisode? {
    guard pointsAtEpisode else { return nil }
    if let tmdbEpisodeID, let hit = episodes.first(where: { $0.tmdbEpisodeID == tmdbEpisodeID }) { return hit }
    guard let episodeNumber else { return nil }
    return episodes.first { $0.episodeNumber == episodeNumber && $0.seasonNumber == season }
  }
}

/// 「继续播放」按需读集列表：几季同时读，读完一季交一季（`next()`），不等同一批里别的季；最多开始读 `budget` 季。
/// 判断定下或页面离开时 `finish()` 不再等还在读的季；会话缓存里共享的那次读取照常读完写进缓存（集列表行、集索引还会用到）。
@MainActor
private final class SeasonListReads {
  private let read: @MainActor (Int) async -> SeriesContinuation.Season?
  private var budget: Int
  private var started: Set<Int> = []
  private var tasks: [Task<Void, Never>] = []
  private var ready: [(number: Int, season: SeriesContinuation.Season?)] = []
  private var waiter: CheckedContinuation<Void, Never>?
  /// 已开始、还没交出去的季。
  private(set) var inFlight: Set<Int> = []
  /// 已读完的季（读到或读失败）。
  private(set) var finished: Set<Int> = []
  /// 读到的集列表（读失败或空列表的季不在里面）。
  private(set) var seasons: [SeriesContinuation.Season] = []

  init(budget: Int, read: @escaping @MainActor (Int) async -> SeriesContinuation.Season?) {
    self.budget = budget
    self.read = read
  }

  nonisolated deinit {}

  /// 按顺序开始读这几季（已开始过的跳过），到上限为止。
  func start(_ numbers: [Int], reserving: Int = 0) {
    for number in numbers where budget > reserving && !started.contains(number) {
      started.insert(number)
      inFlight.insert(number)
      budget -= 1
      let read = read
      tasks.append(
        Task { [weak self] in
          let season = await read(number)
          self?.deliver(number, season)
        })
    }
  }

  private func deliver(_ number: Int, _ season: SeriesContinuation.Season?) {
    ready.append((number, season))
    waiter?.resume()
    waiter = nil
  }

  /// 等下一季读完并收下。没有在读的季时返回 false；调用方被取消时取消在读的季（读取随即结束）。
  func next() async -> Bool {
    if ready.isEmpty {
      guard !inFlight.isEmpty else { return false }
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if ready.isEmpty { waiter = continuation } else { continuation.resume() }
        }
      } onCancel: {
        Task { @MainActor [weak self] in self?.tasks.forEach { $0.cancel() } }
      }
    }
    guard !ready.isEmpty else { return false }
    let next = ready.removeFirst()
    inFlight.remove(next.number)
    finished.insert(next.number)
    if let season = next.season { seasons.append(season) }
    return true
  }

  func finish() {
    tasks.forEach { $0.cancel() }
  }
}

/// 请集列表打开某一集的面板。`id` 每次不同：同一集连按两次也各打开一次。
struct EpisodePanelRequest: Equatable {
  let id = UUID()
  let hint: EpisodeRowHint
}

extension Paginator where ItemType == MediaInfo {
  static func mediaSimilar(apiService: APIService, detail: @escaping @MainActor () -> MediaInfo?) -> Paginator<MediaInfo> {
    var similarSeenKeys = Set<String>()
    return Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService] page in
        guard let media = detail() else { return [] }
        return try await apiService.fetchMediaSimilar(detail: media, page: page)
      },
      processor: { @MainActor items, newItems in
        let unique = MediaInfo.deduplicate(newItems, existingKeys: &similarSeenKeys)
        if !unique.isEmpty {
          items.append(contentsOf: unique)
          return true
        }
        return false
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap { $0 }
      },
      onReset: { @MainActor in
        similarSeenKeys.removeAll()
      },
      onPageLoaded: apiService.accountData.relatedMediaCollector()
    )
  }
}

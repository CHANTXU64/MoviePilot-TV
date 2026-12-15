import Combine
import Foundation

/// 刚播完的是哪部片：详情页据此判断要不要重读观看进度（见 `PlaybackCoordinator.watchStateUpdates`）。
nonisolated struct WatchStateChange: Equatable, Sendable {
  /// 不知道是哪部：从后台回来，期间可能在媒体服务器 App 里看过任何片，每个详情页都重读。
  static let unknown = WatchStateChange(tmdbID: nil, itemIDs: [])

  /// 电影或剧的 TMDB 编号（按集播放时是剧的）；不知道时为 nil。
  let tmdbID: Int?
  /// 播的条目和它所属的剧在服务器上的 ID。
  let itemIDs: Set<String>

  init(tmdbID: Int?, itemIDs: Set<String>) {
    self.tmdbID = tmdbID
    self.itemIDs = itemIDs
  }

  init(_ item: ServerMediaItem, episode: QueuedEpisode?) {
    let movieTMDB = item.kind == .movie ? item.externalID(for: "tmdb").flatMap { Int($0) } : nil
    tmdbID = episode?.context.tmdbID ?? MediaIdentifier.validNumericIdentifier(movieTMDB)
    itemIDs = Set([item.id, item.seriesID].compactMap { $0 })
  }

  /// 是不是 `tmdbID`（详情页的 TMDB 编号）或 `itemID`（详情页在服务器上找到的条目）这部片。刚播的不知道是哪部
  /// （没有 TMDB 编号的媒体库条目）、详情页没有 TMDB 编号（豆瓣、Bangumi 来源）时都算，宁可多读一次。
  func concerns(tmdbID detailTMDB: Int?, itemID: String?) -> Bool {
    guard let tmdbID, let detailTMDB else { return true }
    if tmdbID == detailTMDB { return true }
    return itemID.map(itemIDs.contains) ?? false
  }
}

/// 应用内播放的入口目标。
enum PlaybackTarget: Equatable {
  /// 详情页：MoviePilot 媒体库同步表里的条目 ID，可能是别的服务器上的 ID；已在某台服务器上找到时是那台自己的 ID，
  /// `owner` 记为那台（见 `PlaybackCoordinator.locateLibraryItem`）。
  /// 读进度、起播时在各台可播放的服务器上按 `expected`（类型、外部编号）重新找、核对，见 `PlaybackCoordinator.findLibraryItem`。
  /// `owner` 是条目所属的服务器（不知道时为 nil）：先找它，只在它上面按 ID 兜底。
  case libraryItem(itemID: String, expected: LibraryItemExpectation, owner: String? = nil)
  /// 已知服务器名称和这台服务器自己的条目 ID，没有身份条件可核对（首页「最近添加」里没有 TMDB 编号、直接播放的条目）。
  case serverItem(serverName: String, itemID: String)
  /// 媒体服务器上的一个单集（首页「继续观看」）：严格按用户点的这份文件播，续播点就在它上面。起播前按它所属的整剧
  /// 查 MoviePilot，认出这一集就把队列上下文附加上去（选集、上一集/下一集可用）；认不出或超时就没有上下文，
  /// 仍然播这份文件。不转成按集播放：那道身份门是给「指定了哪一集、没指定文件」的详情页入口用的。
  case serverEpisode(serverName: String, itemID: String)
  /// 详情页（TMDB 来源）的「继续播放」判断按服务器上的这份播（没有反证）。`judgement` 是判断时读到的这份和当成哪一集：
  /// 起播时现读的条目过不了和按集起播同一处复核（`ServerEpisodeIndex.admit`：编号、季号集号、路径变了，或播出日期
  /// 和那一集对不上），之前的判断不算数，不原样播，通知详情页按新数据重新判断（见 `prepare`）。
  case seriesFile(serverName: String, judgement: EpisodeFileJudgement, tmdbID: Int)
  /// 详情页集列表里的一集，带着它所在那一季的集列表：在各台可播放的服务器上找这一集的文件，见 `EpisodeMatching.swift`。
  /// `accepting`：用户在单集面板看过的说明允许试哪些文件，见 `EpisodeMatchAcceptance`。
  case episode(QueuedEpisode, accepting: EpisodeMatchAcceptance)

  /// 服务器上的条目 ID（`libraryItem` 是入库表里的，`serverItem` 是这台服务器的）；单集为 nil。
  var itemID: String? {
    switch self {
    case .libraryItem(let id, _, _), .serverItem(_, let id), .serverEpisode(_, let id): id
    case .seriesFile(_, let judgement, _): judgement.file?.id
    case .episode: nil
    }
  }
}

/// 按集起播时可以试哪些文件，按用户按下时面板显示的说明给：说明之后情况变了（比如没冲突的那台服务器离线），
/// 播放器报错，用户看到新的说明再决定，不替用户放宽。
nonisolated enum EpisodeMatchAcceptance: Comparable, Sendable {
  /// 只播确定的文件：按卡片、遥控器播放键、长按菜单直接起播。
  case confirmedOnly
  /// 详情页「继续播放」：确定的文件之外，也播只按季号集号对上、没有迹象表明是别的集的文件
  /// （`UncertainEpisodeMatch.hasNoContraryEvidence`）。以 MoviePilot 的 TMDB 集列表为准，不弹面板打断观看。
  case consistentNumberMatches
  /// 面板说明了“可能不是这一集”：也试只按季号集号对上、编号没有冲突的文件。
  case numberMatches
  /// 面板说明了“编号属于另一部剧”：编号指向别的剧的文件也试（仍先试没有冲突的）。
  case identityConflicts
}

enum PlaybackError: LocalizedError, Equatable {
  case notAllowed
  case backendTooOld
  case disabledInSettings
  case noPlayableServer
  case serverNotSupported(String)
  case unreachable(server: String, transportSecurity: Bool)
  case noServerUser(server: String)
  case notFound
  case episodeUnavailable(String)
  case unsupportedItemType
  case noEpisodes
  case unsupported(PlaybackUnsupported)
  case server(String)

  /// 把播放错误变成给用户看的一句话（引擎自己失败的文案见 `PlaybackFailureMessage`）。
  static func message(for error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? "播放失败"
  }

  var errorDescription: String? {
    switch self {
    case .notAllowed:
      return "只有管理员账号可以在应用内播放"
    case .backendTooOld:
      return "应用内播放需要 MoviePilot \(InAppPlaybackAvailability.minimumBackendVersion) 及以上版本"
    case .disabledInSettings:
      return "应用内播放已在设置中关闭"
    case .noPlayableServer:
      return "MoviePilot 中没有能在应用内播放的媒体服务器（目前支持 \(MediaServerAdapters.supportedNames)，需启用并填写地址和密钥）"
    case .serverNotSupported(let name):
      return "媒体服务器“\(name)”暂不支持应用内播放，目前只支持 \(MediaServerAdapters.supportedNames)"
    case .unreachable(let server, true):
      return "无法连接“\(server)”：系统不允许连接 http 域名地址，请为媒体服务器配置 https 地址或内网 IP"
    case .unreachable(let server, false):
      return "无法连接“\(server)”，已尝试 MoviePilot 中配置的内网和外网地址"
    case .noServerUser(let server):
      return "在“\(server)”上没有找到可用的用户"
    case .notFound:
      return "未在媒体服务器中找到该条目，可能 MoviePilot 媒体库同步尚未更新"
    case .episodeUnavailable(let message):
      return message
    case .unsupportedItemType:
      return "应用内播放暂只支持电影和剧集"
    case .noEpisodes:
      return "这部剧在媒体服务器中还没有可播放的剧集"
    case .unsupported(let reason):
      return reason.message
    case .server(let message):
      return message
    }
  }
}

/// 解析完成、可以交给播放器的结果。
struct PreparedPlayback {
  let connection: any MediaServerConnection
  let stream: PreparedStream
  private let fallbackDuration: Double?
  /// 按集播放时有：上一集、下一集从它往前后找。
  var episode: QueuedEpisode?
  /// 电影或所属剧的 TMDB 编号。直接播放服务器文件时可能没有队列。
  var workTMDBID: Int?
  /// MoviePilot 的条目信息（见 `PlaybackMetadataLookup`）；MoviePilot 认不出、查询失败或超时为 nil。
  var moviePilot: PlaybackMetadata?

  init(
    connection: any MediaServerConnection, stream: PreparedStream, episode: QueuedEpisode? = nil,
    moviePilot: PlaybackMetadata? = nil
  ) {
    self.connection = connection
    self.stream = stream
    // Emby 默认不探测光盘源的片长，条目时长只对应同条目里的另一个版本。选了没有片长的光盘源时
    // 按片长未知处理，不借用别的版本或条目的时长，避免续播点被当成看完。BDMV / DVD 文件夹同样算光盘源。
    let unprobedDisc = stream.source.isOpticalDisc && (stream.source.runtimeSeconds ?? 0) <= 0
    // 剧集列表可能不带版本。起播时已有完整的可播版本，按和详情页相同的规则判断条目时长是不是花絮的
    // （`PlaybackVersionPolicy.itemRuntimeUse`）；所选版本有片长时用不到这个回退值。
    if unprobedDisc {
      fallbackDuration = nil
    } else if let duration = stream.item.runtimeSeconds,
      PlaybackVersionPolicy.itemRuntimeUse(
        duration, selected: stream.source.runtimeSeconds,
        in: stream.sources.map { ($0.runtimeSeconds, $0.versionHint, $0.isDirectlyPlayable) }) != .item
    {
      fallbackDuration = nil
    } else {
      fallbackDuration = stream.item.runtimeSeconds
    }
    self.episode = episode
    self.moviePilot = moviePilot
  }

  var item: ServerMediaItem { stream.item }
  /// 首选路由的地址；按非地址方式读取时为 nil。播放流程读载荷，测试用它核对起播地址。
  var streamURL: URL? { stream.primary.payload.url }

  /// 播放界面显示的信息：MoviePilot 的为准，缺的项用媒体服务器的。
  var metadata: PlaybackMetadata {
    (moviePilot ?? PlaybackMetadata()).filling(item.metadata)
  }

  var titles: (primary: String, secondary: String?) {
    metadata.playerTitles(isEpisode: item.kind == .episode)
  }

  var title: String { PlaybackTitles.singleLine(titles) }

  var resumePosition: Double? {
    PlaybackResumePolicy.resumePosition(
      positionSeconds: item.resumePositionSeconds, durationSeconds: durationSeconds(playerSeconds: nil))
  }

  /// 所播文件的时长（秒），见 `PlaybackDuration`。`playerSeconds` 是播放器读到的时长，还没读到时传 nil。
  func durationSeconds(playerSeconds: Double?) -> Double? {
    PlaybackDuration.seconds(
      player: playerSeconds, source: stream.source.runtimeSeconds, item: fallbackDuration)
  }
}

/// 播放界面的队列（上一集、下一集、同季列表）从这里取数据。
@MainActor
protocol EpisodeQueueProviding: AnyObject {
  /// `refresh` 时先重新读当前服务器上这部剧的集和当前季的集列表（播完一集要接着播时），不沿用缓存。
  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, from playback: PreparedPlayback, refresh: Bool
  ) async throws -> EpisodeNavigator.Outcome
  func playableEpisodes(inSeason season: Int, from playback: PreparedPlayback) async throws -> [EpisodeQueueEntry]
}

/// 应用内播放的唯一 owner。由 `SessionScope` 持有：换账号或登出时随作用域拆除，正在解析的任务取消、播放器停止。
/// 入口、阶段、换集换版本和详情页读取留在这里；连接和单集对应分别交给 `PlaybackServerPool`、`EpisodeResolver`。
@MainActor
final class PlaybackCoordinator: ObservableObject, EpisodeQueueProviding {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct Failure: Identifiable, Equatable {
    let id = UUID()
    let message: String
  }

  /// 解析、播放二者互斥，同一时间只处于一个阶段。
  enum Phase {
    case idle
    case resolving(Task<Void, Never>)
    case playing(PlaybackSession)
  }

  /// 换集或换版本的结果，交给播放界面提示。
  enum SwitchResult {
    case switched
    case failed(String)
    /// 期间播放已结束或账号已切换。
    case discarded
  }

  /// 起播前最多等这么久，让上一次播放的停止上报和进度写回先发完，续播才读得到刚保存的位置。
  /// 服务器连不上时不会一直停在起播前的黑屏上。
  static let pendingReportWait: Duration = .seconds(5)
  /// 「继续播放」判断之后这份文件的信息变了（编号、季号集号或播出日期），起播前复核不过时提示用户按新数据重新判断。
  static let seriesFileChangedMessage = "媒体服务器上这份文件的信息刚变过（编号、季号集号或播出日期），已重新核对接着看哪一集，请再按一次播放"

  @Published private(set) var phase: Phase = .idle
  @Published var failure: Failure?
  /// 播放结束时的说明（比如下一集在另一台服务器上），不是错误。
  @Published var notice: Failure?

  private var scope: PlaybackScope { serverPool.scope }
  private var apiService: APIService? { scope.apiService }
  /// 所有播放会话共用的上报队列：上一次播放的写回不会晚于下一次播放的上报和写回。
  private let reporter: PlaybackReporter
  private var switchTask: Task<Void, Never>?
  private let serverPool: PlaybackServerPool
  private let episodeResolver: EpisodeResolver
  /// 首页「继续观看」聚焦预热：会话级缓存和还没到点的计时都在这里。
  private let prewarm: PlaybackPrewarmStore
  private let prewarmTiming: PlaybackPrewarmTiming
  /// 播放写回、集索引刷新后作废预热；换账号随协调器一起拆除。
  private var prewarmCancellables: [AnyCancellable] = []

  /// 一轮补查结束时发出这部剧的 TMDB 编号（集索引已作废，结果在本机缓存里），详情页据此重读播放状态：
  /// 查到的集变成能播，“正在核对”的集按查完的结果显示。
  var evidenceUpdates: PassthroughSubject<Int, Never> { episodeResolver.evidenceUpdates }
  /// 这部剧（TMDB 编号）的集索引刚强制重读完（集列表行按了重试、试看提交前复查）：详情页的「继续播放」按新的集索引重算。
  /// 和 `evidenceUpdates`（补查一轮结束）分开：等补查结束的地方不会被它提前叫醒。
  var episodeIndexRefreshes: PassthroughSubject<Int, Never> { episodeResolver.episodeIndexRefreshes }
  /// 一次播放结束、观看进度写回发完（最多等 `pendingReportWait`）后发出刚播的是哪部（见 `WatchStateChange`）：
  /// 集索引已作废，这部片的详情页据此重读每集的已播放进度和「继续播放」，别的详情页不动。
  /// 从后台回到前台时也发一次 `WatchStateChange.unknown`，每个详情页都重读。
  let watchStateUpdates = PassthroughSubject<WatchStateChange, Never>()
  /// 观看进度马上要变（播放器刚关、刚回到前台），`watchStateUpdates` 稍后才发：详情页据此先作废旧的「继续播放」结论，
  /// 这段时间按「播放」时等新结论，不按旧的播。
  let watchStateChanging = PassthroughSubject<WatchStateChange, Never>()
  private var watchStateRefreshTask: Task<Void, Never>?
  /// 结束了、还没发出 `watchStateUpdates` 的播放（见 `refreshWatchStateAfterReports`）。
  private var pendingWatchStateChanges: [WatchStateChange] = []
  /// App 进过后台、还没重读观看进度（见 `refreshWatchStateAfterReturningToForeground`）。
  private var returnsFromBackground = false
  /// App 在后台。
  private var isInBackground = false
  /// 设置页「播放」里的应用内播放开关。
  private let isEnabledInSettings: () -> Bool

  init(
    apiService: APIService, mediaServerSession: URLSession = MediaServerHTTP.sharedSession,
    isEnabledInSettings: @escaping () -> Bool = { PlaybackPreferences.isInAppPlaybackEnabled },
    tmdbDirectory: any TmdbEpisodeDirectory = TmdbLookupStore.shared,
    lookupRoundBudget: Duration = TmdbEpisodeEvidence.roundBudget,
    // 多等几秒：重查间隔按 `now()` 从一轮开始算，到点时不能刚好被它挡住。
    lookupRetryDelay: Duration = .seconds(EpisodeResolver.lookupRoundRetryInterval + 5),
    prewarmTiming: PlaybackPrewarmTiming = PlaybackPrewarmTiming(),
    now: @escaping () -> Date = Date.init
  ) {
    self.isEnabledInSettings = isEnabledInSettings
    let pool = PlaybackServerPool(apiService: apiService, mediaServerSession: mediaServerSession, now: now)
    serverPool = pool
    reporter = PlaybackReporter(scope: pool.scope)
    episodeResolver = EpisodeResolver(
      serverPool: pool, tmdbDirectory: tmdbDirectory,
      lookupRoundBudget: lookupRoundBudget, lookupRetryDelay: lookupRetryDelay, now: now)
    let prewarmStore = PlaybackPrewarmStore(
      scope: pool.scope, serverPool: pool, timing: prewarmTiming, now: now)
    prewarm = prewarmStore
    self.prewarmTiming = prewarmTiming
    prewarmCancellables = [
      watchStateUpdates.sink { [weak prewarmStore] _ in prewarmStore?.invalidate() },
      episodeResolver.episodeIndexRefreshes.sink { [weak prewarmStore] _ in prewarmStore?.invalidate() },
    ]
  }

  var resolvingTask: Task<Void, Never>? {
    guard case .resolving(let task) = phase else { return nil }
    return task
  }

  var session: PlaybackSession? {
    guard case .playing(let session) = phase else { return nil }
    return session
  }

  var isBusy: Bool {
    guard case .idle = phase else { return true }
    return false
  }

  #if TESTING
    var isResolving: Bool { resolvingTask != nil }
    var resolveTaskForTesting: Task<Void, Never>? { resolvingTask }
    var switchTaskForTesting: Task<Void, Never>? { switchTask }
    var reporterForTesting: PlaybackReporter { reporter }
    var episodeResolverForTesting: EpisodeResolver { episodeResolver }
    var serverPoolForTesting: PlaybackServerPool { serverPool }
    /// 这张卡现在的预热状态（只读）：测试用来等预热完成、确认在途或失败后没有缓存。
    func prewarmStateForTesting(_ target: PlaybackTarget) -> PlaybackPrewarmState? {
      PlaybackPrewarmKey(target: target).map { prewarm.state(for: $0) }
    }
    /// 还有没到点的聚焦预热计时：测试用来确认计时已走完。
    var hasPendingPrewarmFocusForTesting: Bool { prewarm.hasPendingFocusForTesting }
    /// 按下播放后是否已经在等预热的共享加载：测试用来确认起播进入了等待，而不是靠固定等待。
    var isWaitingForPrewarmForTesting: Bool { prewarm.resolvingWaitersForTesting > 0 }
  #endif

  /// 当前会话能否在应用内播放：管理员、后端版本支持、设置里没关。各入口另外判断媒体类型和服务器。
  private var allowsPlayback: Bool {
    guard let apiService else { return false }
    return InAppPlaybackAvailability.isEnabledForSession(
      canRequestSuperUserEndpoints: apiService.canRequestSuperUserEndpoints,
      backendVersion: apiService.settings?.BACKEND_VERSION,
      userEnabled: isEnabledInSettings()
    )
  }

  /// 播放用的服务器目录（首页、详情页判断应用内播放入口用）：列表从哪来由连接池统一决定，
  /// 页面不自己读 MoviePilot 的服务器配置。
  func playbackServerCatalog(forceRefresh: Bool = false) async throws -> PlaybackServerCatalog {
    try await serverPool.catalog(forceRefresh: forceRefresh)
  }

  /// `media` 是详情页的 MoviePilot 详情（从详情页起播时）：播放界面的信息直接用它，不再按服务器条目查。
  /// `prewarm`：「继续观看」卡片按下时为 true，起播复用聚焦预热的结果；其他入口不预热，也不等预热。
  func play(_ target: PlaybackTarget, media: MediaInfo? = nil, prewarm: Bool = false) {
    let requested = ContinuousClock.now
    play(
      media: media, prewarmRequest: prewarm ? makePrewarmRequest(for: target, requested: requested) : nil,
      requested: requested
    ) { target }
  }

  /// 先等调用方定下播什么再起播（详情页剧的「播放」在观看进度读完前按下时），期间同样显示「正在准备播放」、可以取消。
  /// `decide` 返回 nil 时不起播：调用方改做了别的（比如打开那一集的面板）；抛错时照常提示失败原因。
  func play(media: MediaInfo? = nil, deciding decide: @escaping @MainActor () async throws -> PlaybackTarget?) {
    play(media: media, prewarmRequest: nil, requested: ContinuousClock.now, deciding: decide)
  }

  private func play(
    media: MediaInfo?, prewarmRequest: PlaybackPrewarmRequest?, requested: ContinuousClock.Instant,
    deciding decide: @escaping @MainActor () async throws -> PlaybackTarget?
  ) {
    // 按下播放后不再预热：还没到点的计时直接停掉（已经在途的加载不取消，起播会等它）。
    // 放在可用性检查之前：播放被拒绝时也不该留着一个到点就会发请求的计时。
    prewarm.cancelFocus()
    guard scope.canContinue, !isBusy, let apiService else { return }
    guard apiService.canRequestSuperUserEndpoints else {
      fail(PlaybackError.notAllowed)
      return
    }
    guard InAppPlaybackAvailability.supports(backendVersion: apiService.settings?.BACKEND_VERSION) else {
      fail(PlaybackError.backendTooOld)
      return
    }
    guard isEnabledInSettings() else {
      fail(PlaybackError.disabledInSettings)
      return
    }
    // 起播还要校验本次会话快照，避免令牌更新前的准备结果接管播放器。
    let snapshot = apiService.sessionSnapshot()
    let task = Task { [weak self] in
      let decided: Result<PlaybackTarget?, Error>
      do { decided = .success(try await decide()) } catch { decided = .failure(error) }
      guard case .success(let target?) = decided else {
        guard let self, !Task.isCancelled else { return }
        self.phase = .idle
        if case .failure(let error) = decided, !(error is CancellationError),
          self.apiService?.isSessionUnchanged(from: snapshot) == true
        {
          self.fail(error)
        }
        return
      }
      let outcome: Result<(playback: PreparedPlayback, prewarm: PlaybackPrewarmState?), Error>
      do {
        guard let self else { return }
        outcome = .success(try await self.prepare(target, media: media, prewarm: prewarmRequest))
      } catch {
        outcome = .failure(error)
      }
      // 取消来自取消按钮或作用域拆除，阶段已由取消方复位。
      guard let self, !Task.isCancelled else { return }
      guard self.apiService?.isSessionUnchanged(from: snapshot) == true else {
        self.phase = .idle
        return
      }
      switch outcome {
      case .success(let result):
        // 有续播点就直接从那里接着播，不询问（HIG「Playing video」：能续播就自动续播）。
        self.start(
          result.playback, at: result.playback.resumePosition ?? 0, requested: requested, prewarm: result.prewarm)
      case .failure(let error):
        self.phase = .idle
        if !(error is CancellationError) { self.fail(error) }
      }
    }
    phase = .resolving(task)
  }

  /// 告诉用户一件事（不是播放失败），比如「继续播放」为什么没法直接播。
  func inform(_ message: String) {
    guard scope.canContinue else { return }
    notice = Failure(message: message)
  }

  func cancelResolving() {
    guard case .resolving(let task) = phase else { return }
    task.cancel()
    phase = .idle
  }

  /// 首页「继续观看」聚焦停留后预热这一张；传 nil 取消还没到点的计时（焦点移走、页面消失）。
  /// 只有动作是 `.play(...)` 的单集、电影卡片会调到这里；`.detail`、`.openInServerApp` 不预热。
  func focusPrewarm(_ target: PlaybackTarget?) {
    guard scope.canContinue, allowsPlayback, let target, let key = PlaybackPrewarmKey(target: target) else {
      prewarm.cancelFocus()
      return
    }
    prewarm.focus(key) { [weak self] in
      guard let self, case .idle = self.phase, self.allowsPlayback, self.scope.canContinue else {
        return false
      }
      return true
    }
  }

  /// 「继续观看」起播要看的预热和等待上限：单集的剧集上下文 5 秒、电影的显示信息 3 秒，都从按下播放算起。
  private func makePrewarmRequest(
    for target: PlaybackTarget, requested: ContinuousClock.Instant
  ) -> PlaybackPrewarmRequest? {
    guard let key = PlaybackPrewarmKey(target: target) else { return nil }
    let timeout: Duration
    if case .serverEpisode = target {
      timeout = prewarmTiming.contextTimeout
    } else {
      timeout = prewarmTiming.metadataTimeout
    }
    return PlaybackPrewarmRequest(key: key, deadline: requested.advanced(by: timeout))
  }

  /// 播放界面关闭后收尾。只结束给定的会话：界面的关闭回调可能晚于下一次播放开始。
  /// `notice` 是播放结束时要告诉用户的说明（比如下一集在另一台服务器上）。
  func endSession(_ session: PlaybackSession, notice: String? = nil) {
    guard isPlaying(session) else { return }
    switchTask?.cancel()
    switchTask = nil
    phase = .idle
    session.stop()
    if let notice { self.notice = Failure(message: notice) }
    refreshWatchStateAfterReports(WatchStateChange(session.item, episode: session.episode))
    // 播放期间进过后台、已经回到前台：期间可能在媒体服务器 App 里看过别的片，每个详情页都重读。还在后台时等回到前台再读。
    if returnsFromBackground, !isInBackground {
      returnsFromBackground = false
      refreshWatchStateAfterReports(.unknown)
    }
  }

  /// 停止上报和进度写回由 `session.stop()` 排进上报队列；发完后作废集索引（里面记的续播点、已看完是旧的），再通知详情页重读。
  /// 上一次的还没发出时新的一次又结束了：两次都要发（播的可能是不同的片），等后一次的写回发完一起发。
  private func refreshWatchStateAfterReports(_ change: WatchStateChange) {
    watchStateChanging.send(change)
    watchStateRefreshTask?.cancel()
    if !pendingWatchStateChanges.contains(change) { pendingWatchStateChanges.append(change) }
    watchStateRefreshTask = Task { [weak self] in
      guard let self else { return }
      await self.reporter.waitForQueued(atMost: Self.pendingReportWait)
      guard self.scope.canContinue else { return }
      self.episodeResolver.invalidateEpisodeIndexes()
      let changes = self.pendingWatchStateChanges
      self.pendingWatchStateChanges = []
      changes.forEach(self.watchStateUpdates.send)
    }
  }

  /// App 进了后台：可能去了媒体服务器 App 看片，回来时重读观看进度。
  func noteEnteredBackground() {
    returnsFromBackground = true
    isInBackground = true
  }

  /// 从后台回到前台：期间可能在媒体服务器 App 里看过（本应用收不到），作废集索引、通知每个详情页重读每集的已播放进度
  /// 和「继续播放」。只是短暂不活跃（没进后台）时不读；正在应用内播放时等播完一起通知（见 `endSession`）。
  func refreshWatchStateAfterReturningToForeground() {
    isInBackground = false
    guard returnsFromBackground, session == nil else { return }
    returnsFromBackground = false
    guard scope.canContinue else { return }
    refreshWatchStateAfterReports(.unknown)
  }

  /// App 离开前台（回主屏、打开 App 切换器）时保存正在播放条目的观看进度，播放不结束。
  /// 之后 App 可能被系统回收或被用户关掉，停止上报和写回就再也发不出去；申请一段后台执行时间等写回发完。
  func saveProgressForBackground() {
    guard let session else { return }
    session.saveProgress()
    let reporter = reporter
    BackgroundExecution.run(named: "保存播放进度") { await reporter.waitForQueued() }
  }

  func tearDown() {
    // 预热先拆：停掉还没到点的计时、作废缓存，之后不再为旧账号发请求。
    prewarm.tearDown()
    prewarmCancellables.forEach { $0.cancel() }
    prewarmCancellables = []
    serverPool.tearDown()
    reporter.tearDown()
    switchTask?.cancel()
    switchTask = nil
    watchStateRefreshTask?.cancel()
    watchStateRefreshTask = nil
    pendingWatchStateChanges = []
    switch phase {
    case .resolving(let task): task.cancel()
    case .playing(let session): session.stop()
    case .idle: break
    }
    phase = .idle
    episodeResolver.tearDown()
  }

  /// 详情页的条目 ID 不带服务器名，可能来自任何一台媒体服务器，不同服务器的数字 ID 还会撞号（同类服务器之间也会）。
  /// 只启用了一台服务器（且可在应用内播放）、入库查询也没说条目属于别的服务器时，ID 只可能来自它，不必确认，起播时再找；
  /// 否则在每台可播放的服务器上找这个条目（见 `findLibraryItem`），第一台找到的为准：返回的仍是媒体库条目，带着身份条件
  /// （类型、外部编号），ID 换成那台服务器自己的、所属服务器记为那台。读进度、起播时按它重新找、重新核对，
  /// 期间在服务器上改认成别的片也不会播错；只按服务器和 ID 读就核对不了了。
  /// `preferredServer` 是 MoviePilot 入库查询给的所属服务器，先查它。
  /// 确认不在任何一台上时返回 nil（不显示播放）；无法确认（连不上、服务器报错等）时仍返回媒体库条目，起播时再逐台找。
  func locateLibraryItem(
    _ itemID: String, expected: LibraryItemExpectation, preferredServer: String? = nil
  ) async -> PlaybackTarget? {
    guard scope.canContinue, allowsPlayback, apiService != nil else { return nil }
    guard let catalog = try? await serverPool.catalog() else { return nil }
    return try? await locateLibraryItem(itemID, expected: expected, preferredServer: preferredServer, catalog: catalog)
  }

  /// 同 `locateLibraryItem(_:expected:preferredServer:)`，目录由调用方传入（同一次判断里已经读过，不重复读配置）。
  func locateLibraryItem(
    _ itemID: String, expected: LibraryItemExpectation, preferredServer: String? = nil,
    catalog: PlaybackServerCatalog
  ) async throws -> PlaybackTarget? {
    guard scope.canContinue, allowsPlayback else { throw CancellationError() }
    return try await serverPool.withCatalog(startingAt: catalog) { current in
      try await self.locateLibraryItem(itemID, expected: expected, owner: preferredServer, in: current)
    }
  }

  private func locateLibraryItem(
    _ itemID: String, expected: LibraryItemExpectation, owner preferredServer: String?, in catalog: PlaybackServerCatalog
  ) async throws -> PlaybackTarget? {
    let playable = catalog.playable(preferring: preferredServer)
    guard !playable.isEmpty else { return nil }
    let libraryItem = PlaybackTarget.libraryItem(itemID: itemID, expected: expected, owner: preferredServer)
    if let only = playable.first, catalog.itemIDPolicy(on: only.name) == .single,
      preferredServer == nil || preferredServer == only.name
    {
      return libraryItem
    }
    var isUncertain = false
    for server in playable {
      do {
        let found = try await serverPool.withConnection(to: server) {
          try await self.findLibraryItem(itemID, expected: expected, owner: preferredServer, catalog: catalog, on: $0)
        }
        if let found { return .libraryItem(itemID: found.id, expected: expected, owner: server.name) }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        isUncertain = true
      }
    }
    return isUncertain ? libraryItem : nil
  }

  /// 读详情页这部剧（`target` 是入库查询找到的整剧条目）在可播放服务器上的集和观看记录，第一台找到这部剧的为准。
  /// 刚播完回到详情页时，先等进度写回发完（最多 `pendingReportWait`），读到的才是刚看到的位置。
  /// 应用内播放不可用、哪台都没找到或都读不到时为 nil：详情页照常显示「播放」，集列表按默认的季。
  /// 有 `context`（详情页有 TMDB 编号）时读这台服务器上这部剧的每一份副本（几个媒体库各有一份时，在哪份上看的都算，
  /// 和集列表找的是同一批，见 `EpisodeResolver.readSeries`）；没有时只读 `target` 那一份。
  func seriesProgress(for target: PlaybackTarget, context: EpisodePlaybackContext? = nil) async -> EpisodeResolver.SeriesProgress? {
    if let context { return await seriesProgress(context) }
    return await withLocatedLibraryItem(target) { server, connection, found -> EpisodeResolver.SeriesProgress? in
      guard found.kind == .series else { return nil }
      let episodes = try await connection.episodes(seriesID: found.id)
      return EpisodeResolver.seriesProgress(server: server.name, episodes: episodes, connection: connection)
    }
  }

  /// 读到这部剧在服务器上的观看进度（有 TMDB 编号时读各份副本）。调用方在进入前复核门禁并等过进度写回。
  private func seriesProgress(_ context: EpisodePlaybackContext) async -> EpisodeResolver.SeriesProgress? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    return await episodeResolver.seriesProgress(context)
  }

  // MARK: - 按集播放（转发给 EpisodeResolver）

  /// 详情页每一集能不能播，与 `episodes` 一一对应：在各台可播放的服务器上找，确定有的优先，其次第一台有的（见 `EpisodeAvailability.resolve`）。
  /// 不提供应用内播放（非管理员、后端版本过低、没有可播放的服务器）时返回 nil，详情页不显示播放状态。
  /// `forceRefresh` 时重新读各服务器上这部剧的集（比如重新进入详情页），不沿用缓存。
  func episodeAvailability(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false
  ) async -> [EpisodeAvailability]? {
    guard scope.canContinue, allowsPlayback else { return nil }
    return await episodeResolver.episodeAvailability(
      for: episodes, context: context, forceRefresh: forceRefresh)
  }

  /// 同 `episodeAvailability`，另外带回能播的集在服务器上的文件时长和观看进度。
  func episodePlaybackLookup(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false
  ) async -> EpisodePlaybackLookup? {
    guard scope.canContinue, allowsPlayback else { return nil }
    return await episodeResolver.episodePlaybackLookup(
      for: episodes, context: context, forceRefresh: forceRefresh)
  }

  /// 详情页「继续播放」一次判断：读这部剧的观看记录，观看记录那台的集索引按这一次读到的集建。
  /// 先等上一次播放的进度写回发完（最多 `pendingReportWait`），读到的才是刚看到的位置。
  func seriesContinuation(
    _ context: EpisodePlaybackContext, forceRefresh: Bool = false,
    prefetch: (EpisodeResolver.SeriesProgress, MoviePilotReads) async -> Void = { _, _ in }
  ) async -> EpisodeResolver.SeriesContinuationRead? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    return await episodeResolver.seriesContinuation(context, forceRefresh: forceRefresh, prefetch: prefetch)
  }

  /// 试看的这一集整理好了：叫媒体服务器马上入库，不等它自己发现新文件（规则见 `EpisodeResolver.requestLibraryScan`）。
  func requestLibraryScan(context: EpisodePlaybackContext, scope: LibraryScanRequest) async {
    guard self.scope.canContinue, allowsPlayback else { return }
    await episodeResolver.requestLibraryScan(context: context, scope: scope)
  }

  /// 这部剧的补查结果可能变了：它的集索引按新结果重建，通知详情页重读。
  func evidenceChanged(_ tmdbID: Int) {
    episodeResolver.evidenceChanged(tmdbID)
  }

  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, from playback: PreparedPlayback, refresh: Bool = false
  ) async throws -> EpisodeNavigator.Outcome {
    try await scope.run { try await episodeResolver.adjacentEpisode(direction, from: playback, refresh: refresh) }
  }

  func playableEpisodes(inSeason season: Int, from playback: PreparedPlayback) async throws -> [EpisodeQueueEntry] {
    try await scope.run { try await episodeResolver.playableEpisodes(inSeason: season, from: playback) }
  }

  /// 详情页电影看到了哪里（0…1，规则见 `PlaybackResumePolicy.progressFraction`），「继续播放」按钮画已播放进度条用。
  /// 以服务器此刻的续播点为准（找到条目时一起读到的）。没看、看完了、读不到时为 nil。
  func movieProgress(for target: PlaybackTarget) async -> Double? {
    let fraction: Double?? = await withLocatedLibraryItem(target, includingMediaSources: true) {
      server, connection, fresh -> Double?? in
      guard fresh.kind == .movie else { return nil }
      let fraction = PlaybackResumePolicy.progressFraction(
        positionSeconds: fresh.resumePositionSeconds, durationSeconds: fresh.runtimeSeconds)
      Logger.info(
        "[Playback] 电影观看进度：服务器 \(server.name)，用户 \(connection.userID)，条目 \(fresh.id)，"
          + "续播点 \(Int(fresh.resumePositionSeconds)) 秒，时长 \(fresh.runtimeSeconds.map { "\(Int($0)) 秒" } ?? "未知")，"
          + "已看完 \(fresh.played)")
      return .some(fraction)
    }
    return fraction ?? nil
  }

  /// 在可播放的服务器上找到详情页的条目（电影或整部剧），交给 `body` 读它的观看记录；第一台 `body` 给出结果的为准。
  /// 找法与起播相同（见 `prepare`）：入库条目按外部编号找、只在所属服务器上按 ID 兜底。
  /// 起播前先等上一次播放的进度写回发完（最多 `pendingReportWait`）。
  /// `includingMediaSources` 只有详情页进度分母修正要（§7.1），起播和查找条目都不带。
  private func withLocatedLibraryItem<T>(
    _ target: PlaybackTarget, includingMediaSources: Bool = false,
    _ body: @escaping (PlaybackServer, any MediaServerConnection, ServerMediaItem) async throws -> T?
  ) async -> T? {
    guard scope.canContinue, allowsPlayback, apiService != nil else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    return try? await serverPool.withCatalog { catalog in
      try await self.withLocatedLibraryItem(target, in: catalog, includingMediaSources: includingMediaSources, body)
    }
  }

  private func withLocatedLibraryItem<T>(
    _ target: PlaybackTarget, in catalog: PlaybackServerCatalog, includingMediaSources: Bool,
    _ body: (PlaybackServer, any MediaServerConnection, ServerMediaItem) async throws -> T?
  ) async throws -> T? {
    let itemID: String
    let expected: LibraryItemExpectation?
    let owner: String?
    let candidates: [PlaybackServer]
    switch target {
    case .libraryItem(let id, let expectation, let libraryOwner):
      (itemID, expected, owner) = (id, expectation, libraryOwner)
      candidates = catalog.playable(preferring: libraryOwner)
    case .serverItem(let serverName, let id), .serverEpisode(let serverName, let id):
      (itemID, expected, owner) = (id, nil, nil)
      candidates = [try catalog.serverForDirectItem(named: serverName)]
    case .seriesFile(let serverName, let judgement, _):
      guard let file = judgement.file else { return nil }
      (itemID, expected, owner) = (file.id, nil, nil)
      candidates = [try catalog.serverForDirectItem(named: serverName)]
    case .episode:
      return nil
    }
    guard scope.canContinue else { return nil }
    for server in candidates {
      do {
        let result = try await serverPool.withConnection(to: server) { connection -> T? in
          let found = try await self.findLibraryItem(
            itemID, expected: expected, owner: owner, catalog: catalog,
            includingMediaSources: includingMediaSources, on: connection)
          try self.scope.check()
          guard let found else { return nil }
          return try await body(server, connection, found)
        }
        if let result { return result }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        Logger.warning("[Playback] 读观看进度失败（\(server.name)）：\(PlaybackError.message(for: error))")
      }
    }
    return nil
  }

  /// 首页「最近添加」的卡片按下做什么：一次读这台服务器上的这些条目，看各自有没有 TMDB 编号（剧是整部剧的编号）。
  /// 条目上的编号就是 MoviePilot 同步媒体库时读的那个，按它打开的详情页与这份文件一一对应。
  /// 返回读到的条目（不在服务器上、不是电影或剧的不在里面）；应用内播放不可用、服务器读不到时为 nil，调用方改按标题识别。
  func libraryItemLinks(serverName: String, itemIDs: [String]) async -> [String: LibraryItemLink]? {
    guard scope.canContinue, allowsPlayback, apiService != nil, !itemIDs.isEmpty else { return nil }
    guard let catalog = try? await serverPool.catalog(),
      let server = catalog.playableServer(named: serverName)
    else { return nil }
    return await libraryItemLinks(server: server, itemIDs: itemIDs)
  }

  func libraryItemLinks(server: PlaybackServer, itemIDs: [String]) async -> [String: LibraryItemLink]? {
    guard scope.canContinue, allowsPlayback, !itemIDs.isEmpty else { return nil }
    let items = try? await serverPool.withNamedConnection(to: server) {
      connection -> [ServerMediaItem]? in
      // 这条连接不支持一次读多个条目时不猜，交给调用方按标题识别。
      guard connection.capabilities.contains(.batchItemLookup) else { return nil }
      return try await connection.items(ids: itemIDs)
    }
    guard let items = items ?? nil, scope.canContinue else { return nil }
    var links: [String: LibraryItemLink] = [:]
    for item in items {
      if let link = LibraryItemLink(item: item) { links[item.id] = link }
    }
    return links
  }

  /// 首页「继续观看」的详情与搜索入口用：按用户点的条目认出是哪部片，给出带 TMDB 编号的媒体信息。
  /// 电影用条目自己的外部编号（有 TMDB 编号直接用，只有豆瓣编号时查 MoviePilot 详情）；单集用 `SeriesId` 对应整剧的
  /// （单集编号不是剧的编号），复用播放界面信息那条链。
  /// 不要求应用内播放可用——这条路正是应用内播放不可用、服务器又不支持深链时才走的，所以不能用 `libraryItemLinks`。
  /// 读不到、认不出或超时返回 nil，调用方退回按标题识别。
  func resumeItemIdentity(serverName: String, itemID: String) async -> MediaInfo? {
    guard scope.canContinue, apiService != nil,
      let catalog = try? await serverPool.catalog(),
      let server = catalog.playableServer(named: serverName)
    else { return nil }
    guard scope.canContinue else { return nil }
    return await PlaybackMetadataLookup.withinTimeout {
      try? await self.serverPool.withNamedConnection(to: server) {
        connection -> MediaInfo? in
        guard let item = try await connection.item(id: itemID, timeout: MediaServerHTTP.quickTimeout)
        else { return nil }
        switch item.kind {
        case .episode:
          // 单集自己的编号不是剧的编号，详情页要的是整剧。
          return await PlaybackMetadataLookup.seriesDetail(
            for: item, media: nil, on: connection, scope: self.scope)
        case .movie, .series:
          let type = item.kind == .movie ? "电影" : "电视剧"
          guard let query = PlaybackMetadataLookup.lookupMedia(externalIDs: item.externalIDs, type: type)
          else { return nil }
          if let tmdbID = query.tmdb_id {
            return MediaInfo(tmdb_id: tmdbID, source: "themoviedb", title: item.name, type: type)
          }
          // 只有豆瓣编号：查 MoviePilot 详情（同单集查整剧那一跳），和单集的身份规则一致。
          return await PlaybackMetadataLookup.mediaDetail(of: item, type: type, scope: self.scope)
        case .other:
          return nil
        }
      }
    }
  }

  /// 在一台服务器上找详情页的条目（电影或整部剧），返回这台服务器自己的条目（ID 可能与 MoviePilot 给的不同）。
  /// 先按外部编号找（同一部片在各台服务器上 ID 不同也能找到），找到就用；找不到再按 MoviePilot 给的 ID 兜底（见 `PlaybackServerPool.idFallbackStrictness`）。
  /// 都没找到、但其中一步出错时抛出那个错误（先报按外部编号查找的）：无法确认这台上没有。
  private func findLibraryItem(
    _ itemID: String, expected: LibraryItemExpectation?, owner: String?, catalog: PlaybackServerCatalog,
    includingMediaSources: Bool = false, on connection: any MediaServerConnection
  ) async throws -> ServerMediaItem? {
    let policy = catalog.itemIDPolicy(on: connection.serverName)
    guard let expected else {
      return try await connection.item(id: itemID, timeout: MediaServerHTTP.quickTimeout)
    }
    var searchFailure: Error?
    // 这条连接不支持按外部编号搜索时只用 MoviePilot 给的 ID 兜底，不猜。
    if connection.capabilities.contains(.externalIDSearch) {
      switch try await serverPool.recovering({
        try await connection.items(matching: expected, includingMediaSources: includingMediaSources)
      }) {
      case .success(let items):
        if let item = items.first(where: { expected.accepts($0, strict: true) }) { return item }
      case .failure(let error):
        searchFailure = error
      }
    }
    guard let strictness = policy.strictness(on: connection.serverName, owner: owner, expected: expected) else {
      if let searchFailure { throw searchFailure }
      return nil
    }
    switch try await serverPool.recovering({ try await connection.item(id: itemID, timeout: MediaServerHTTP.quickTimeout) }) {
    case .success(let item?) where expected.accepts(item, strict: strictness):
      return item
    case .success:
      if let searchFailure { throw searchFailure }
      return nil
    case .failure(let error):
      throw searchFailure ?? error
    }
  }

  // MARK: - 解析

  private func isPlaying(_ session: PlaybackSession) -> Bool {
    guard case .playing(let current) = phase else { return false }
    return current === session
  }

  /// 媒体服务器配置很少变化，平时用会话缓存；解析失败时重新读一次，
  /// 配置确实变了才用新配置重试。遇到证书错误的服务器只尝试用户新配置的连接地址。
  private func prepare(
    _ target: PlaybackTarget, media: MediaInfo?, prewarm: PlaybackPrewarmRequest?
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    var certificateFailures: [String: MediaServerError] = [:]
    return try await serverPool.withCatalog(policy: .preparation) { catalog in
      try await self.prepare(
        target, catalog: catalog, media: media, prewarm: prewarm, certificateFailures: &certificateFailures)
    }
  }

  private func prepare(
    _ target: PlaybackTarget, catalog: PlaybackServerCatalog, media: MediaInfo?,
    prewarm request: PlaybackPrewarmRequest?, certificateFailures: inout [String: MediaServerError]
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    // 「继续观看」的单集：用户点的是这台服务器上的这份文件（续播点就在它上面），起播严格按它播，
    // 不走按集播放的身份门——那道门是给「用户指定了哪一集、没指定文件」的详情页入口用的，
    // 在这里会让本来能播的文件因为集索引读不到或认不出而报错。补到的剧集上下文只作为附加信息挂上去，
    // 选集面板和播完自动下一集照常用它；补不到就没有面板，仍然播这份文件。
    var episodeContext: QueuedEpisode?
    var seriesDetail: MediaInfo?
    /// 「继续观看」的预热结果：命中直接用，在途在按下播放后的剩余预算内等同一个加载。
    /// 等到的加载没有结果（超时、失败或查不到）时直接放行、不再补一次冷读（这次没有队列上下文或
    /// MoviePilot 显示信息）；命中结果与这个入口要的类型不一致时，按冷起播处理、仍按原流程现读。
    var prewarmState: PlaybackPrewarmState?
    var metadata = PlaybackPreparation.MetadataSource.lookup
    if let request {
      let outcome = await prewarm.resolve(request)
      prewarmState = outcome.state
      if outcome.state != .cold {
        if let value = outcome.value {
          if !value.isEmpty, case .serverEpisode = target, let episode = value.episode {
            episodeContext = episode.queued
            seriesDetail = episode.detail
          } else if !value.isEmpty, case .serverItem = target, let movie = value.movie {
            metadata = .prefetched(movie)
          } else if !value.isEmpty {
            // 预热跑完但结果类型与这个入口不一致：按冷起播处理，下面按原流程现读。
            prewarmState = .cold
          } else {
            // 等到的加载跑完但没有结果（条目不在、认不出、读不到或失败）：按超时放行，不再补冷读。
            metadata = .prefetched(nil)
          }
        } else {
          metadata = .prefetched(nil)
        }
      }
    }
    let itemID: String
    let expected: LibraryItemExpectation?
    var owner: String?
    let candidates: [PlaybackServer]
    /// 「继续播放」判断时读到的这份（见 `PlaybackTarget.seriesFile`）和那部剧的 TMDB 编号。
    var judged: (judgement: EpisodeFileJudgement, tmdbID: Int)?
    switch target {
    case .libraryItem(let id, let expectation, let libraryOwner):
      itemID = id
      expected = expectation
      owner = libraryOwner
      candidates = catalog.playable(preferring: libraryOwner)
      guard !candidates.isEmpty else { throw PlaybackError.noPlayableServer }
    case .serverItem, .seriesFile, .serverEpisode:
      let serverName: String
      if case .seriesFile(let name, let judgement, let tmdbID) = target, let file = judgement.file {
        (serverName, itemID) = (name, file.id)
        judged = (judgement, tmdbID)
      } else if case .serverItem(let name, let id) = target {
        (serverName, itemID) = (name, id)
      } else if case .serverEpisode(let name, let id) = target {
        (serverName, itemID) = (name, id)
      } else {
        throw PlaybackError.notFound
      }
      expected = nil
      candidates = [try catalog.serverForDirectItem(named: serverName)]
    case .episode(let queued, let acceptance):
      return (
        try await episodeResolver.prepareEpisode(
          queued, accepting: acceptance, catalog: catalog,
          certificateFailures: &certificateFailures), nil
      )
    }

    // 媒体库条目逐台找（所属服务器在前），第一台找到的为准。MoviePilot `/mediaserver/play` 只拿 ID 逐台试、
    // 认第一台有这个 ID 的；这里按外部编号找、只在所属服务器上按 ID 兜底，撞号时不播错片，各台 ID 不同也能找到。
    var firstError: Error?
    for server in candidates {
      do {
        let prepared = try await serverPool.withPreparationConnection(
          to: server, certificateFailures: &certificateFailures
        ) {
          connection -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?)? in
          let found = try await self.findLibraryItem(
            itemID, expected: expected, owner: owner, catalog: catalog, on: connection)
          try self.scope.check()
          guard let item = found else { return nil }
          // 「继续播放」判断之后这份文件过不了起播复核（和按集起播同一处）：之前的判断不算数，不原样播，
          // 请详情页按新数据重新判断。
          if let judged, ServerEpisodeIndex.admit(item, as: judged.judgement) != .same {
            Logger.info("[Playback] “\(connection.serverName)”上接着看的那份文件起播前复核不过，不按之前的判断起播，重新判断")
            self.episodeIndexRefreshes.send(judged.tmdbID)
            throw PlaybackError.episodeUnavailable(Self.seriesFileChangedMessage)
          }
          if case .serverEpisode = target, prewarmState == nil || prewarmState == .cold {
            let resolved = await self.resolvedServerEpisode(item, on: connection)
            try self.scope.check()
            episodeContext = resolved?.queued
            seriesDetail = resolved?.detail
          }
          // 「继续观看」补到的整剧详情直接当已知详情用，直播路径不再重跑一遍识别。
          var prepared = try await PlaybackPreparation.prepare(
            item, on: connection, media: media ?? seriesDetail, scope: self.scope, metadata: metadata)
          if let judged { prepared.workTMDBID = judged.tmdbID }
          // 预热的上下文按 10 分钟缓存：起播时这份文件必须是单集，且还是预热那一份，才挂队列上下文。
          var state = prewarmState
          if let episodeContext, item.kind == .episode, item.id == episodeContext.preferredFile?.itemID {
            prepared.episode = episodeContext
          } else if episodeContext != nil {
            // 预热拿到的上下文挂不上（条目已不是那一集或类型变了）：这次实际没用上，日志不写命中。
            state = .cold
          }
          return (prepared, state)
        }
        if let prepared { return prepared }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        if firstError == nil { firstError = error }
      }
    }
    throw firstError ?? PlaybackError.notFound
  }

  /// 「继续观看」补剧集上下文最多等这么久：要读整剧详情和这一季的集列表，比只取显示信息宽一点。
  /// 超时就退回直接播这份文件（没有选集和连播），不让起播一直等。
  nonisolated static let serverEpisodeContextTimeout: Duration = .seconds(5)

  /// 「继续观看」的单集：按 `SeriesId` 找到服务器上的整剧，再按整剧的外部编号查 MoviePilot 详情和这一季的集列表，
  /// 认出这一集就建队列上下文（选集面板、播完自动下一集用），并把整剧详情一起交给调用方当已知详情，
  /// 直播路径不再重跑一遍识别。复用播放界面信息那条链（`PlaybackMetadataLookup.seriesDetail` / `episodeInSeason`）。
  /// 这份上下文不决定播哪一份文件：起播严格按用户点的那份播（见 `prepare`）。
  /// 服务器读不到、不是单集、整剧或这一集认不出、超时都返回 nil，那时没有选集面板，仍然播这份文件。
  private func resolvedServerEpisode(
    _ item: ServerMediaItem, on connection: any MediaServerConnection
  ) async -> (queued: QueuedEpisode, detail: MediaInfo)? {
    guard item.kind == .episode else { return nil }
    let serverName = connection.serverName
    return await PlaybackMetadataLookup.withinTimeout(Self.serverEpisodeContextTimeout) {
      let context = await PlaybackPrewarmStore.episodeContext(
        for: item, serverName: serverName, on: connection, scope: self.scope)
      return context.map { ($0.queued, $0.detail) }
    }
  }

  // MARK: - 播放

  private func start(
    _ prepared: PreparedPlayback, at position: Double, requested: ContinuousClock.Instant,
    prewarm: PlaybackPrewarmState? = nil
  ) {
    let session = PlaybackSession(
      prepared: prepared, startPosition: position, reporter: reporter,
      trackStore: TrackMemoryStore(profile: apiService?.profileKey), versionStore: scope.versionStore,
      startup: PlaybackStartup(requested: requested, prewarm: prewarm))
    session.episodeQueue = self
    session.onFailure = { [weak self, weak session] message in
      guard let self, let session else { return }
      self.endSession(session)
      self.failure = Failure(message: message)
    }
    phase = .playing(session)
  }

  // MARK: - 播放中换集、换版本

  /// 在当前播放界面里改播另一集或另一个版本（对应 Swiftfin 的 `playNewItem`）。
  /// 沿用当前会话的服务器连接，为新条目重新取播放信息、选版本；成功后会话换成新条目，
  /// 上一条目照常上报停止，播放界面随后起播新条目。新的切换会取代仍在进行的切换，被取代的不再回报。
  /// `episode` 是详情页集列表里的那一集和它所在那一季的列表（按集播放时），上下文沿用当前会话冻结的。
  func switchItem(
    to itemID: String, mediaSourceID: String? = nil, startPosition: Double = 0, episode: QueuedEpisode? = nil,
    in session: PlaybackSession, completion: @escaping (SwitchResult) -> Void = { _ in }
  ) {
    guard let apiService, isPlaying(session) else {
      completion(.discarded)
      return
    }
    let snapshot = apiService.sessionSnapshot()
    let requested = ContinuousClock.now
    let connection = session.connection
    let queued = episode.flatMap { requested in
      session.episode.map {
        QueuedEpisode(context: $0.context, episode: requested.episode, seasonEpisodes: requested.seasonEpisodes)
      }
    }
    switchTask?.cancel()
    switchTask = Task { [weak self] in
      let outcome: Result<PreparedPlayback, Error>
      do {
        guard let coordinator = self else { throw CancellationError() }
        try coordinator.scope.check()
        if let queued, mediaSourceID == nil {
          outcome = .success(try await coordinator.episodeResolver.prepareSwitchedEpisode(itemID, queued, on: connection))
        } else {
          guard let item = try await connection.item(id: itemID, timeout: nil) else {
            throw PlaybackError.notFound
          }
          outcome = .success(
            try await coordinator.scope.run {
              try await PlaybackPreparation.prepare(
                item, on: connection, scope: coordinator.scope, preferredSourceID: mediaSourceID, episode: queued)
            })
        }
      } catch {
        outcome = .failure(error)
      }
      // 取消只来自新的切换、结束会话或登出：`switchTask` 已归新任务或已清空。
      guard let self, !Task.isCancelled else { return }
      self.switchTask = nil
      let result: SwitchResult
      if !self.isPlaying(session) || self.apiService?.isSessionUnchanged(from: snapshot) != true {
        result = .discarded
      } else {
        switch outcome {
        case .success(var prepared):
          // 换版本还是同一个条目，沿用已有的 MoviePilot 信息，不再查一次。
          if prepared.moviePilot == nil, prepared.item.id == session.item.id {
            prepared.moviePilot = session.playback.moviePilot
            prepared.workTMDBID = session.episode?.context.tmdbID ?? session.playback.workTMDBID
          }
          session.replaceItem(with: prepared, startPosition: startPosition, startup: PlaybackStartup(requested: requested))
          result = .switched
        case .failure(let error) where error is CancellationError:
          result = .discarded
        case .failure(let error):
          let message = PlaybackError.message(for: error)
          Logger.warning("[Playback] 切换条目失败: \(message)")
          result = .failed(message)
        }
      }
      completion(result)
    }
  }

  private func fail(_ error: Error) {
    let message = PlaybackError.message(for: error)
    Logger.error("[Playback] 应用内播放失败: \(message)")
    failure = Failure(message: message)
  }
}

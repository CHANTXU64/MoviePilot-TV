import Combine
import Foundation

extension PlaybackScope {
  func transferRecords(
    queries: [String], tmdbID: Int, previous: [String: TransferRecordQuery],
    pageSize: Int, budget: TransferRecordQuery.Budget, targets: Set<TransferRecordQuery.Target> = [],
    checkedCoverage: Set<String> = [], valid: @MainActor () -> Bool = { true }
  ) async throws -> TransferRecordQuery.Batch {
    guard tmdbID > 0 else { throw CancellationError() }
    return try await TransferRecordQuery.readBatch(
      queries: queries, tmdbID: tmdbID, previous: previous, pageSize: pageSize, budget: budget,
      targets: targets, checkedCoverage: checkedCoverage
    ) { query, page in
      try await self.withAPI { service in
        guard valid() else { throw CancellationError() }
        return try await service.readingTransferHistory {
          try await $0.fetchEpisodeMatchTransferRecords(title: query, page: page, count: pageSize)
        }
      }
    }
  }
}

/// 单集对应：详情页每一集能不能播、点「播放」时试哪份文件、播完接着看哪一集，以及后台补查单集身份。
/// 自己持有集索引、整理记录和补查轮次；只通过 `PlaybackServerPool` 取连接，不直接依赖某类媒体服务器。
/// 随会话作用域拆除：换账号或登出时在途任务取消、缓存和补查记录一并清掉。
@MainActor
final class EpisodeResolver {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 服务器上一部剧的集索引沿用的时长：详情页的每集状态、起播和上一集/下一集共用，短时间内不重复读整部剧的集。
  static let episodeIndexTTL: TimeInterval = 60
  private static let indexCapacity = 16
  /// 一部剧的整理记录沿用的时长。期间服务器上出现读的时候没有的文件（比如刚入库的一集），或强制重读时，提前增量读一次。
  static let transferRecordTTL: TimeInterval = 600
  /// 单集对应读整理记录时每页的条数和最多读几页：记录多的剧只用最近的这些，没对上记录的文件照常按季号集号对应。
  static let transferRecordPageSize = 500
  static let transferRecordPageLimit = 10
  /// 留着做增量读的剧数，超出时丢掉最久没用的。
  static let transferRecordHistoryCapacity = 32
  /// 一轮补查结束后，这么久之内不再开下一轮。
  static let lookupRoundRetryInterval: TimeInterval = 600
  /// 读集索引时最多跟几次补查版本的变化。
  static let evidenceFollowLimit = 3
  /// 续播只核实紧邻的页外集，避免打开详情页时逐集读取剩余整季。
  private static let continuationSupplementLimit = 3

  static func evidenceUnsettledMessage(server: String) -> String {
    "“\(server)”上这部剧的核对结果正在更新，稍后再试"
  }
  private var scope: PlaybackScope { serverPool.scope }
  let serverPool: PlaybackServerPool
  private let reporter: PlaybackReporter
  private nonisolated struct IndexKey: Hashable, Sendable {
    let series: Int
    let lookup: String
    let panel: Bool
  }
  private let episodeIndexes: CoalescingCache<IndexKey, ServerEpisodeIndex>
  private let groupHints: CoalescingCache<String, EpisodeGroupRecovery.Hints>
  private var groupHintUpdates: [String: Task<Void, Never>] = [:]
  /// 同一账号与授权来源下，按 TMDB 整剧编号和查询词合并各台服务器的读取。
  private let transferRecords: CoalescingCache<String, SeriesTransferRecords>
  /// 各部剧上次读到的整理记录和要过记录的文件，过了 `transferRecordTTL` 也留着，下次从这里增量读。
  private var transferRecordHistory: [String: TransferRecordHistory] = [:]
  private var transferUpdates: [String: Task<Void, Never>] = [:]
  /// 各台服务器的媒体库配置（单集元数据来源）和读到的时间。只在补查一轮里读，建对应表时只看这里；
  /// 过了 `PlaybackServerPool.connectionTTL` 重新读，改了刮削配置最多过这么久就按新的判断。
  private var libraryProfiles: [String: (profiles: [MediaLibraryProfile], readAt: Date)] = [:]
  /// 单集对应直接请求 TMDB 补查（带本机缓存和限速）。
  private let tmdbDirectory: any TmdbEpisodeDirectory
  /// 进行中的补查：键是“服务器|TMDB 编号”，同一部剧在同一台服务器上同时只有一轮。
  private var lookupRounds: [String: LookupRound] = [:]
  /// 各部剧上一轮补查的开始时间：没查全的过一阵才再查，不随每次打开详情页重开一轮。
  private var lastLookupRound: [String: (startedAt: Date, files: Set<String>)] = [:]
  /// 各部剧在补查里核对过的文件（一轮结束时记上，按 `Candidate.lookupKey`：条目 ID 加核对用的编号）。没核对过的文件
  /// 没查清时，没找到的集先显示正在核对、不能试看；核对过但没查清的，之后在后台重查，不挡试看。条目还是那个、编号换了，
  /// 按没核对过算。
  private var checkedLookupFiles: [String: Set<String>] = [:]
  /// 一轮到点结束后，等已经发出的请求回来再通知一次（它们的结果会写进缓存，到点时还没回来）。
  private var lateLookupNotices: [String: Task<Void, Never>] = [:]
  /// 一轮没查全时，过了重查间隔再通知一次：详情页一直开着也会重读、开下一轮补查，“稍后自动重试”不落空。
  private var lookupRetries: [String: Task<Void, Never>] = [:]
  /// 没查全的一轮结束后多久通知重查，测试可以改短。
  private let lookupRetryDelay: Duration
  /// 各部剧（TMDB 编号）的补查结果版本，放进集索引的缓存键。一轮补查结束时只递增这部剧的，让它的集索引按新结果重建，
  /// 不作废别的剧（它们可能正在读）。
  private var evidenceVersions: [Int: Int] = [:]
  /// 搜索可能在重刮削后仍返回旧编号。只对已与整剧详情矛盾的副本要求重新读取，不把它当成缺集。
  private struct DisputedCopy: Hashable {
    let destination: PlaybackServer.Destination
    let series: Int
    let copy: String
  }
  private var disputedCopies = Set<DisputedCopy>()
  /// 上次读到的 MoviePilot 集列表语言（`TMDB_LOCALE`），只读缓存时按它挑要比的其他语言。
  private var tmdbLocale: String?
  private let serverReadTimeout: Duration
  private let lookupRoundBudget: Duration
  private let now: () -> Date
  /// 一轮补查结束时发出这部剧的 TMDB 编号（集索引已作废，结果在本机缓存里），详情页据此重读播放状态：
  /// 查到的集变成能播，“正在核对”的集按查完的结果显示。
  let evidenceUpdates = PassthroughSubject<Int, Never>()
  /// 这部剧（TMDB 编号）的集索引刚强制重读完（集列表行按了重试、试看提交前复查）：详情页的「继续播放」按新的集索引重算。
  /// 和 `evidenceUpdates`（补查一轮结束）分开：等补查结束的地方不会被它提前叫醒。
  let episodeIndexRefreshes = PassthroughSubject<Int, Never>()
  /// 文件选择改变时整剧重算。清单缺口只影响用该服务器的观看记录选出的集。
  struct ContinuationInvalidation {
    let series: Int
    var incompleteSources: Set<PlaybackServer.Destination> = []
  }
  let continuationInvalidations = PassthroughSubject<ContinuationInvalidation, Never>()
  /// 正在播的这部剧在这次会话里读到过的非空集列表，按季。
  private struct KnownSeasons {
    let series: String
    var lists: [Int: [MoviePilotEpisode]] = [:]
  }

  /// MoviePilot 在这一季确实没有集和读 TMDB 失败时都返回空列表；接口缓存过期或被空列表覆盖后就没有旧值了，所以另外记一份。
  /// 只记正在播的这部剧（换剧就清掉），随作用域拆除。
  private var knownSeasons: KnownSeasons?
  private var previousRecoveries: [EpisodeGroupRecovery.Previous] = []

  init(
    serverPool: PlaybackServerPool, reporter: PlaybackReporter,
    tmdbDirectory: any TmdbEpisodeDirectory = TmdbLookupStore.shared,
    lookupRoundBudget: Duration = TmdbEpisodeEvidence.roundBudget, serverReadTimeout: Duration = .seconds(10),
    // 多等几秒：重查间隔按 `now()` 从一轮开始算，到点时不能刚好被它挡住。
    lookupRetryDelay: Duration = .seconds(EpisodeResolver.lookupRoundRetryInterval + 5),
    now: @escaping () -> Date = Date.init
  ) {
    self.serverPool = serverPool
    self.reporter = reporter
    self.tmdbDirectory = tmdbDirectory
    self.lookupRoundBudget = lookupRoundBudget
    self.serverReadTimeout = serverReadTimeout
    self.lookupRetryDelay = lookupRetryDelay
    self.now = now
    groupHints = CoalescingCache(
      ttl: Self.transferRecordTTL, capacity: Self.transferRecordHistoryCapacity, renewsTTLOnAccess: false,
      cancelsAbandonedLoads: true, now: now)
    // 建集索引会分批读很多份集列表：没人等了（详情页离开）就取消，不再往下派发。
    episodeIndexes = CoalescingCache(
      ttl: Self.episodeIndexTTL, capacity: Self.indexCapacity, renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
      ttlForValue: { $0.usesHistoryPreview ? nil : Self.episodeIndexTTL }, now: now)
    transferRecords = CoalescingCache(
      ttl: Self.transferRecordTTL, capacity: Self.transferRecordHistoryCapacity, renewsTTLOnAccess: false,
      ttlForValue: { value in
        // 本地预览核对失败时，页面接到通知会立刻重读。只在本次集索引的有效期内复用失败状态。
        if let check = value.verified, check.queries.isEmpty { return check.failed ? Self.episodeIndexTTL : nil }
        return Self.transferRecordTTL
      }, now: now)
  }

  func tearDown() {
    groupHintUpdates.values.forEach { $0.cancel() }
    groupHintUpdates.removeAll()
    groupHints.invalidateAll()
    episodeIndexes.invalidateAll()
    transferUpdates.values.forEach { $0.cancel() }
    transferUpdates.removeAll()
    transferRecords.invalidateAll()
    transferRecordHistory = [:]
    disputedCopies.removeAll()
    libraryProfiles = [:]
    lookupRounds.values.forEach { $0.cancel() }
    lookupRounds = [:]
    lateLookupNotices.values.forEach { $0.cancel() }
    lateLookupNotices = [:]
    lookupRetries.values.forEach { $0.cancel() }
    lookupRetries = [:]
    knownSeasons = nil
    previousRecoveries.removeAll()
  }

  /// 一次播放结束、进度写回发完后作废集索引（里面记的续播点、已看完是旧的），下次详情页重读时重建。
  func invalidateEpisodeIndexes(for changes: [WatchStateChange] = []) {
    let ids = changes.compactMap(\.tmdbID)
    guard !ids.isEmpty, ids.count == changes.count else {
      episodeIndexes.invalidateAll()
      return
    }
    // 同剧的不同连接、文件副本、编排和选版面板一起失效。
    episodeIndexes.invalidate { ids.contains($0.series) }
  }

  /// 一部剧在媒体服务器上的观看进度：详情页的「继续播放」和集列表默认停的位置用。
  struct SeriesProgress: Equatable, Sendable {
    let serverName: String
    let destination: PlaybackServer.Destination
    let nativeNext: PlaybackEpisodeProgress.UpNext?
    /// 服务器上有文件的最新正片季。
    let latestSeason: Int?
    let nativeLastWatched: ServerMediaItem?

    /// 分季位置核实后，选服、预读、页外补查和接播都从同一份观看记录出发。
    var orderedWatch: PlaybackEpisodeProgress.Reached?
    var upNext: PlaybackEpisodeProgress.UpNext? {
      guard let orderedWatch else { return nativeNext }
      if orderedWatch.resumes { return .init(episode: orderedWatch.file, resumes: true) }
      // 已看完时只保留服务器推荐的未看文件，不能重新用上原生顺序中的旧续播点。
      return nativeNext?.resumes == true ? nil : nativeNext
    }

    var lastWatched: ServerMediaItem? {
      guard let orderedWatch else { return nativeLastWatched }
      return orderedWatch.resumes ? nil : orderedWatch.file
    }

    var watched: ServerMediaItem? { upNext?.resumes == true ? upNext?.episode : lastWatched }
  }

  /// 读详情页这部剧在可播放服务器上的集和观看记录，第一台找到这部剧的为准。调用方已经等过进度写回并复核了门禁。
  /// 哪台都没找到或都读不到时为 nil：详情页照常显示「播放」，集列表按默认的季。
  /// 有 `context`（详情页有 TMDB 编号）时读这台服务器上这部剧的每一份副本（几个媒体库各有一份时，在哪份上看的都算，
  /// 和集列表找的是同一批，见 `readSeries`）。
  func seriesProgress(_ context: EpisodePlaybackContext) async -> SeriesProgress? {
    try? await serverPool.withCatalog { catalog in
      try await self.firstSeries(context, in: catalog)?.progress
    }
  }

  /// 观看记录和按集续播共用同一轮查找。重读目录时，从第一台开始按新目录重新核对。
  private struct SeriesSnapshot {
    let server: PlaybackServer
    let series: SeriesRead
    let read: PlaybackProgressRead
    var progress: SeriesProgress
    var remembered = false

    /// 原入库目标被移除后，只有本轮匹配到的整剧条目能作为后续重读的入口。
    var libraryItem: MediaServerItemRef? {
      guard let id = series.copies.first?.id.nilIfBlank else { return nil }
      return MediaServerItemRef(itemID: id, server: server.name, origin: .server(server.destination))
    }
  }

  private func seriesSnapshot(
    _ context: EpisodePlaybackContext, on server: PlaybackServer, in catalog: PlaybackServerCatalog,
    progressRead: PlaybackProgressRead, forceRefresh: Bool, last: EpisodeFileMemory.LastServer? = nil
  ) async throws -> SeriesSnapshot? {
    try await serverPool.withConnection(to: server) { connection -> SeriesSnapshot? in
      var series = try await self.readSeries(
        context, on: connection, policy: catalog.itemIDPolicy(on: server.name, for: context))
      guard !series.copies.isEmpty else { return nil }
      // 搜索或个别副本失败只影响判缺，不能丢掉其他副本已经读到的观看记录。
      if let failure = series.failures.first, !series.episodes.contains(where: { $0.hasFile }) { throw failure }
      series.episodes = try await progressRead.includingParts(
        series.episodes, on: connection, workTMDBID: context.tmdbID, forceRefresh: forceRefresh,
        checkingContinuation: true)
      // 看完的可能是合并文件。不先确认它包含到哪一集，就会把同一个文件当成下一集从头再放。
      if let mp = connection as? MoviePilotServerConnection,
        let last = PlaybackEpisodeProgress.lastWatched(in: series.episodes), let number = last.episodeNumber {
        let season = last.seasonNumber
        series.episodes = try await mp.client.combining(series.episodes, forceRefresh: forceRefresh) {
          $0 == season && $1.contains(number + 1)
        }
      }
      try ServerEpisodeRead.checkContinuation(series.episodes, gaps: series.gaps)
      let progress = Self.seriesProgress(server: server, episodes: series.episodes, connection: connection)
      var snapshot = SeriesSnapshot(server: server, series: series, read: progressRead, progress: progress)
      if let last, last.server == server.name, series.episodes.contains(where: { $0.hasFile }) {
        let owner = try await self.serverPool.memoryOwner(for: server, on: connection, restoring: [last.owner])
        snapshot.remembered = last.owner.matches(owner)
      }
      return snapshot
    }
  }

  private func firstSeries(
    _ context: EpisodePlaybackContext, in catalog: PlaybackServerCatalog, forceRefresh: Bool = false,
    onMissing: (PlaybackCoordinator.HeaderAvailability) -> Void = { _ in }
  ) async throws -> SeriesSnapshot? {
    let progressRead = reporter.progressRead
    var failed = false
    for server in catalog.playable(preferring: context.libraryItem?.server) {
      do {
        let read = try await seriesSnapshot(
          context, on: server, in: catalog, progressRead: progressRead, forceRefresh: forceRefresh)
        if let read { return read }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        failed = true
        Logger.warning("[Playback] 读观看进度失败（\(server.name)）：\(PlaybackError.message(for: error))")
      }
    }
    onMissing(failed ? .retryable : .unavailable)
    return nil
  }

  /// 观看进度读到了什么，写进日志便于排查「明明看过却没显示继续播放」：用的是哪台服务器、哪个用户，
  /// 有几集看过、几集有续播点，最后接着看哪一集。
  static func seriesProgress(
    server: PlaybackServer, episodes: [ServerMediaItem], connection: any MediaServerConnection
  ) -> SeriesProgress {
    let upNext = PlaybackEpisodeProgress.upNext(in: episodes)
    let progress = SeriesProgress(
      serverName: server.name, destination: server.destination, nativeNext: upNext, latestSeason: PlaybackEpisodeProgress.latestSeason(in: episodes),
      nativeLastWatched: upNext?.resumes == true ? nil : PlaybackEpisodeProgress.lastWatched(in: episodes))
    Logger.info(seriesProgressSummary(progress, episodes: episodes, connection: connection))
    return progress
  }

  private static func seriesProgressSummary(
    _ progress: SeriesProgress, episodes: [ServerMediaItem], connection: any MediaServerConnection
  ) -> String {
    func label(_ item: ServerMediaItem) -> String {
      "S\(item.seasonNumber.map(String.init) ?? "?")E\(item.episodeNumber.map(String.init) ?? "?")"
    }
    let withFile = episodes.filter { $0.kind == .episode && $0.hasFile }
    let played = withFile.filter(\.watchState.completed).map(label)
    let resumable = withFile.filter(\.watchState.resumes).map { "\(label($0))@\(Int($0.watchState.watchedSeconds))s" }
    let upNext = progress.upNext.map { "\(label($0.episode))\($0.resumes ? "（接着看）" : "（从头）")" } ?? "无"
    return "[Playback] 剧集观看进度：服务器 \(progress.serverName)，用户 \(connection.userID)，有文件 \(withFile.count) 集，"
      + "已看完 \(played.isEmpty ? "无" : played.joined(separator: " "))，"
      + "有续播点 \(resumable.isEmpty ? "无" : resumable.joined(separator: " "))，接着看 \(upNext)"
  }

  // MARK: - 按集播放

  /// 详情页每一集能不能播，与 `episodes` 一一对应：在各台可播放的服务器上找，确定有的优先，其次第一台有的（见 `EpisodeAvailability.resolve`）。
  /// 调用方先判断当前会话能不能应用内播放；这里只负责找服务器上能播的集。
  /// `forceRefresh` 时重新读各服务器上这部剧的集（比如重新进入详情页），不沿用缓存。
  func episodeAvailability(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false
  ) async -> [EpisodeAvailability]? {
    return await episodePlaybackLookup(
      for: episodes, context: context, forceRefresh: forceRefresh, forDisplay: false,
      checking: forceRefresh && episodes.count == 1 ? episodes.first : nil)?.availability
  }

  /// 详情页还需要能播的那份文件的时长和进度。只查是否可播（如试看入库轮询）时不读分段。
  func episodePlaybackLookup(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false,
    forDisplay: Bool = true, allowsHistoryPreview: Bool = true, checking target: MoviePilotEpisode? = nil,
    checkingFile: ServerFileRef? = nil,
    panel: PlaybackPanelRead? = nil, onUpdate: (@MainActor (EpisodePlaybackLookup) -> Void)? = nil
  ) async -> EpisodePlaybackLookup? {
    guard scope.canContinue else { return nil }
    let progressRead = reporter.progressRead
    let result: EpisodePlaybackLookup?
    var incompleteSources: Set<PlaybackServer.Destination> = []
    do {
      result = try await serverPool.withCatalog(panel: panel) { catalog in
        guard catalog.hasPlayableServer else { return nil }
        let round = RefreshRound(
          forced: forceRefresh, allowsPreview: forDisplay && allowsHistoryPreview && !forceRefresh, panel: panel)
        let ids = Set(episodes.compactMap(\.tmdbEpisodeID))
        // 普通清单各服独立读取，成功结果和在途请求由会话缓存共享。
        let reads = forceRefresh ? MoviePilotReads(scope: self.scope, context: context, forced: true) : nil
        let native = try await self.episodeLookups(
          context, catalog: catalog, forceRefresh: forceRefresh, refresh: round, reads: reads, checking: target,
          remembering: ids, progressive: onUpdate != nil
        ) { lookups, pending in
          guard let onUpdate else { return }
          let partial = try await self.displayLookup(
            episodes, context: context, lookups: lookups, catalog: catalog, forDisplay: true,
            progressRead: progressRead, round: round, pending: pending, includeParts: false)
          try self.scope.check()
          onUpdate(partial)
        }
        guard !native.isEmpty else { return nil }
        let lookups = try await self.recoverForDisplay(
          in: native, ids: ids, context: context, catalog: catalog, round: round, reads: reads, episodes: episodes
        ) { partial in
          guard let onUpdate, !forceRefresh || panel != nil else { return }
          let update = try await self.displayLookup(
            episodes, context: context, lookups: partial, catalog: catalog, forDisplay: forDisplay,
            progressRead: progressRead, round: round, includeParts: panel == nil)
          try self.scope.check()
          onUpdate(update)
        }
        incompleteSources = Set(lookups.compactMap { lookup in
          guard case .loaded(let index) = lookup, index.blocksContinuation else { return nil }
          return catalog.playableServer(named: index.serverName)?.destination
        })
        return try await self.displayLookup(
          episodes, context: context, lookups: lookups, catalog: catalog, forDisplay: forDisplay,
          progressRead: progressRead, round: round, checking: target, checkingFile: checkingFile)
      }
    } catch {
      if error is CancellationError || !scope.canContinue { return nil }
      let failure = EpisodeAvailability.failed("没能从 MoviePilot 读取媒体服务器配置：\(PlaybackError.message(for: error))")
      return EpisodePlaybackLookup(
        availability: episodes.map { _ in failure }, serverRuntimeSeconds: episodes.map { _ in nil },
        pendingFiles: .init(catalogUnavailable: panel != nil))
    }
    guard scope.canContinue, let result else { return nil }
    // 集列表行强制重查（用户按了重试、试看提交前复查）：集索引重建了，通知详情页按新的重算「继续播放」。
    if !incompleteSources.isEmpty {
      continuationInvalidations.send(.init(series: context.tmdbID, incompleteSources: incompleteSources))
    } else if forceRefresh {
      episodeIndexRefreshes.send(context.tmdbID)
    }
    return result
  }

  /// Local 建库或离线时会返回成功的空列表。没有分库归属时，只有所有可见分库
  /// 都不可用才能据此推迟缺集判断。这个信号不参与选片、续播和队列。
  private func localMissingStatus(
    context: EpisodePlaybackContext, lookups: [ServerEpisodeLookup], catalog: PlaybackServerCatalog,
    round: RefreshRound
  ) async throws -> EpisodeAvailability? {
    guard let local = catalog.playable.first(where: \.isMoviePilotLocal),
      context.libraryItem?.server == local.name || (context.libraryItem?.server == nil && catalog.playable.count == 1),
      case .loaded(let index)? = lookups.first(where: { $0.serverName == local.name }),
      index.episodeIDs.isEmpty, let api = scope.apiService, api.supportsLocalMediaServer else { return nil }
    let server = MediaLibraryServer(name: local.name, destination: local.destination)
    guard api.canBrowseLibrary(on: server) else { return nil }
    if let status = round.localMissingStatus { return status }
    // 空集列表可能来自刚离线的目录，不能用首页缓存的在线状态确认缺集。
    let libraries = await PlaybackMetadataLookup.withinTimeout(round.panel?.remaining ?? PlaybackMetadataLookup.timeout) {
      try? await api.fetchMediaServerLibraries(server: server, forceRefresh: true)
    }
    try scope.check()
    try serverPool.checkDestination(local.destination)
    let status: EpisodeAvailability
    if let libraries {
      if !libraries.isEmpty, libraries.allSatisfy({ $0.indexState != nil }) {
        status = .localIndexUnavailable(libraries.contains { $0.indexState == .indexing } ? .indexing : .offline)
      } else {
        status = .notOnServer
      }
    } else {
      // 上次有在线的库不能证明这次仍然在线，尤其是即将创建试看时的强制核对。
      status = .failed("暂时无法读取本地媒体库状态，请重新核对")
    }
    round.localMissingStatus = status
    return status
  }

  private func displayLookup(
    _ episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, lookups: [ServerEpisodeLookup],
    catalog: PlaybackServerCatalog, forDisplay: Bool, progressRead: PlaybackProgressRead, round: RefreshRound,
    checking target: MoviePilotEpisode? = nil, checkingFile: ServerFileRef? = nil,
    pending: Set<String> = [], includeParts: Bool = true
  ) async throws -> EpisodePlaybackLookup {
    let panel = round.panel
    let forceRefresh = round.forced
    let searching = catalog.playable.first { pending.contains($0.name) }
    // 同服其他副本还在读取时，已核实的首选只需等优先级更高的记录。
    let saved = pending.isEmpty ? [] : fileMemory?.records(for: context.tmdbID) ?? []
    let waiting = Set(saved.enumerated().compactMap { order, record -> Int? in
      guard pending.contains(record.server) else { return nil }
      for case .loaded(let index) in lookups where (index.rememberedOrder[record.episode] ?? -1) >= order {
        return nil
      }
      return record.episode
    })
    // 集卡片和提交试看前的强制复查使用同一判断。已有播放候选不受其他文件核对失败的影响。
    func trialStatus(for episode: MoviePilotEpisode) -> EpisodeAvailability? {
      for case .loaded(let index) in lookups {
        if let status = index.unresolvedTrialStatus(for: episode) { return status }
      }
      return nil
    }
    var availability = episodes.map { episode in
      let live = EpisodeAvailability.resolve(episode, lookups: lookups)
      let checked = live.allowsTrial ? (trialStatus(for: episode) ?? live) : live
      guard forDisplay, let id = episode.tmdbEpisodeID else { return checked }
      if let searching, !live.isPlayable || waiting.contains(id) {
        return .checking(server: searching.name, files: 0)
      }
      // 预览只让本服仍需按号确认的卡片等待已有查询，不能替别的服务器或有冲突的文件放行。
      if case .uncertain(let server, let match) = live,
        !match.acceptsCardPlayback, !match.requiresManualConfirmation {
        for case .loaded(let index) in lookups where index.serverName == server
          && index.usesHistoryPreview && index.cachedEpisodeIDs.contains(id) {
          return .cached(server: server, checking: true)
        }
      }
      guard live.allowsTrial else { return live }
      for case .loaded(let index) in lookups where index.cachedEpisodeIDs.contains(id) {
        return .cached(server: index.serverName, checking: index.usesHistoryPreview)
      }
      return checked
    }
    if pending.isEmpty, availability.contains(.notOnServer),
      let status = try await localMissingStatus(context: context, lookups: lookups, catalog: catalog, round: round) {
      availability = availability.map { $0 == .notOnServer ? status : $0 }
    }
    guard forDisplay else {
      return EpisodePlaybackLookup(availability: availability, serverRuntimeSeconds: episodes.map { _ in nil })
    }
    let files = episodes.enumerated().map { offset, episode in
      pending.isEmpty || availability[offset].isPlayable ? EpisodeAvailability.serverFile(episode, lookups: lookups) : nil
    }
    var states = files.map { $0?.item.watchState }
    // 卡片只补本季实际展示的文件。不能把同编号的其他服务器副本的观看记录合进来。
    var missingParts: [Int: String] = [:]
    for server in catalog.playable where includeParts {
      let indices = files.indices.filter { files[$0]?.server == server.name }
      var items = indices.compactMap { files[$0]?.item }
      // 复用详情页已确认的分卷。摘要没有分段数时只补核影响续播的最后一集，不逐集请求详情。
      for i in items.indices where items[i].isEpisodeSummary {
        let key = PlaybackItemCache.Key(server: server, itemID: items[i].id)
        if let detail = self.scope.items.cachedDetail(for: key), detail.hasMultipleParts {
          items[i].supplementEpisode(from: detail)
        }
      }
      guard items.contains(where: { progressRead.needsWatchStateRead($0) || ($0.isEpisodeSummary && $0.watchState.completed) })
      else { continue }
      func markMissing(_ offset: Int) {
        if let id = episodes[offset].tmdbEpisodeID { missingParts[id] = server.name }
      }
      func markUnread() {
        for (offset, item) in zip(indices, items) where item.hasMultipleParts || item.partList == .unverified
          || (item.isEpisodeSummary && item.watchState.completed) {
          markMissing(offset)
        }
      }
      if panel?.remaining == .zero {
        markUnread()
        continue
      }
      // 建连和地址重探也消耗面板预算。分卷用建连后的剩余时间，保留各集已完成的结果。
      let resolved = try await self.serverPool.recovering {
        let connection: any MediaServerConnection
        if let panel {
          let opened: Result<any MediaServerConnection, Error>? = await PlaybackMetadataLookup.withinTimeout(panel.remaining) {
            do { return .success(try await self.serverPool.withConnection(to: server, panel: panel) { $0 }) }
            catch { return .failure(error) }
          }
          try self.scope.check()
          guard let opened, panel.remaining > .zero else { throw URLError(.timedOut) }
          connection = try opened.get()
        } else {
          connection = try await self.serverPool.withConnection(to: server) { $0 }
        }
        return try await progressRead.includingParts(
          items, on: connection, workTMDBID: context.tmdbID, forceRefresh: forceRefresh, checkingContinuation: true,
          budget: panel?.remaining ?? .seconds(MediaServerHTTP.quickTimeout))
      }
      if case .success(let parts) = resolved {
        for (i, item) in zip(indices, parts) {
          states[i] = item.watchState
          if item.needsPartRetry { markMissing(i) }
        }
      } else {
        markUnread()
      }
    }
    var instances: [PlaybackServer.Destination: String] = [:]
    for server in catalog.playable where server.access == .moviePilot {
      instances[server.destination] = self.serverPool.presentedInstance(for: server)
    }
    var candidates: [Int: [EpisodeFileCandidate]] = [:]
    let canCheckNFO = scope.apiService?.canReadDiscs == true
    for (offset, episode) in episodes.enumerated() {
      guard let id = episode.tmdbEpisodeID, pending.isEmpty || availability[offset].isPlayable else { continue }
      var options: [EpisodeFileCandidate] = []
      for case .loaded(let index) in lookups {
        guard let server = catalog.playableServer(named: index.serverName) else { continue }
        var local = index.candidates(
          for: id, series: context.tmdbID, on: server, presentedInstance: instances[server.destination])
        if canCheckNFO, server.access == .embyDirect {
          for i in local.indices where EpisodeNFO.canCheck(local[i], in: index) {
            local[i].sidecar = .canCheck
          }
          if forceRefresh, target == episode {
            try await self.checkSidecars(in: &local, for: episode, on: server, prioritizing: checkingFile)
          }
        }
        options += local
      }
      // 编号指向别剧的文件不提供进度，面板仍要先展示与警告对应的那一份。
      let position: Int?
      if let selected = files[offset] {
        position = options.firstIndex { $0.id.server == selected.server && $0.id.itemID == selected.item.id }
      } else if case .uncertain(let server, let match) = availability[offset] {
        position = options.firstIndex { $0.id.server == server && $0.match == match }
      } else {
        position = nil
      }
      if let position, position > 0 {
        let first = options.remove(at: position)
        options.insert(first, at: 0)
      }
      if !options.isEmpty { candidates[id] = options }
    }
    var gaps = PendingEpisodeFiles(servers: Set(catalog.playable.filter { pending.contains($0.name) }.map(\.destination)))
    for lookup in lookups {
      guard let server = catalog.playableServer(named: lookup.serverName) else { continue }
      switch lookup {
      case .failed: gaps.servers.insert(server.destination)
      case .loaded(let index):
        gaps.servers.remove(server.destination)
        if panel != nil, index.copyCoverage != EpisodeCopyCoverage() {
          gaps.copies[server.destination] = index.copyCoverage
        }
      }
    }
    return EpisodePlaybackLookup(
      availability: availability, serverRuntimeSeconds: states.map { $0?.duration },
      watchProgress: states.map { $0?.fraction },
      combinedLabels: EpisodePlaybackLookup.combinedLabels(episodes: episodes, files: files, lookups: lookups),
      candidates: candidates,
      pendingFiles: gaps,
      missingParts: missingParts,
      incompleteServers: lookups.compactMap { lookup in
        switch lookup {
        case .failed(let server, _): return server
        case .loaded(let index):
          return index.incompleteReason != nil ? index.serverName : nil
        }
      }, canSupplementEpisodes: context.episodeGroup == nil && lookups.contains { lookup in
        if case .loaded(let index) = lookup { return !index.supplementalSeasons.isEmpty }
        return false
      })
  }

  /// 仅为单集面板补充核对结果，不改变起播、续播、连播和试看共用的索引。
  private func checkSidecars(
    in files: inout [EpisodeFileCandidate], for target: MoviePilotEpisode, on server: PlaybackServer,
    prioritizing selected: ServerFileRef?
  ) async throws {
    var candidates = files.filter { $0.sidecar == .canCheck }
    guard !candidates.isEmpty else { return }
    // 只调整本次读取顺序，原始候选、默认播放文件与续播位置保持不变。
    if let selected, let index = candidates.firstIndex(where: { $0.id == selected }), index > 0 {
      let first = candidates.remove(at: index)
      candidates.insert(first, at: 0)
    }
    do {
      let matches = try await serverPool.withConnection(to: server) { [candidates] connection in
        try await EpisodeNFO.matchingFiles(candidates, target: target, on: connection, scope: self.scope)
      }
      for i in files.indices where matches.contains(files[i].id.itemID) {
        files[i].sidecar = .matched
      }
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try scope.check()
    }
  }

  /// 单集面板打开时读一次这一集会先播的那份文件：各版本和它们的音轨、字幕。只读信息，不开始播放。
  /// 没有对应的文件或读取失败时为 nil，面板不显示这一块。
  func episodeFileDetails(
    for episode: MoviePilotEpisode, context: EpisodePlaybackContext, candidate: EpisodeFileCandidate? = nil,
    panel: PlaybackPanelRead
  ) async -> EpisodeFileDetails? {
    guard scope.canContinue else { return nil }
    do {
      return try await serverPool.withCatalog { catalog in
        let server: PlaybackServer
        let item: ServerMediaItem
        let preview: EpisodeFileCandidate?
        if let candidate {
          guard candidate.episode == episode.tmdbEpisodeID, candidate.series == context.tmdbID else { return nil }
          server = try catalog.serverForDirectItem(named: candidate.id.server, destination: candidate.destination)
          item = candidate.item
          preview = candidate
        } else {
          guard let id = episode.tmdbEpisodeID else { return nil }
          let round = RefreshRound(forced: false, panel: panel)
          let native = try await self.episodeLookups(
            context, catalog: catalog, refresh: round, checking: episode, remembering: [id])
          let lookups = EpisodeAvailability.serverFile(episode, lookups: native) != nil ? native
            : try await self.recoverMissing(
              in: native, ids: [id], context: context, catalog: catalog, round: round, episodes: [episode])
          guard let selected = EpisodeAvailability.serverFile(episode, lookups: lookups),
            let current = catalog.playableServer(named: selected.server) else { return nil }
          server = current
          item = selected.item
          preview = lookups.lazy.compactMap { lookup -> EpisodeFileCandidate? in
            guard case .loaded(let index) = lookup, index.serverName == current.name,
              let id = episode.tmdbEpisodeID else { return nil }
            return index.candidates(
              for: id, series: context.tmdbID, on: current, presentedInstance: self.serverPool.presentedInstance(for: current)
            ).first { $0.id.itemID == selected.item.id }
          }.first
        }
        return try await self.serverPool.withConnection(to: server, panel: panel) { connection in
          var details = try await PlaybackPreparation.fileDetails(
            of: item, on: connection, scope: self.scope, workTMDBID: context.tmdbID,
            originalLanguage: context.originalLanguage(for: preview),
            useMemory: candidate?.isManualOnly != true, candidate: preview)
          details.supportsFileMemory = self.serverPool.memoryUser(on: connection) != nil
          return details
        }
      }
    } catch {
      if !(error is CancellationError), scope.canContinue {
        Logger.warning("[Playback] 单集面板没能读取文件信息: \(PlaybackError.message(for: error))")
      }
      return nil
    }
  }

  // MARK: 单集文件的选择与复用

  private var fileMemory: EpisodeFileMemory? {
    scope.apiService.map { EpisodeFileMemory(data: $0.accountData) }
  }

  /// 主动改变文件选择或发现整剧身份冲突后，旧的头部动作在重算期间也不能使用。
  func fileChoiceChanged(_ series: Int) {
    evidenceChanged(series)
    continuationInvalidations.send(.init(series: series))
  }

  private func rejectCopy(_ copy: String, series: Int, on destination: PlaybackServer.Destination) {
    if disputedCopies.insert(DisputedCopy(destination: destination, series: series, copy: copy)).inserted {
      fileChoiceChanged(series)
    }
  }

  /// MP 的季清单可能不含编号。先核实面板曾用过的详情，再让新清单补齐同一条目的编号。
  private func refreshPanelDetail(
    _ candidate: EpisodeFileCandidate?, on connection: any MediaServerConnection
  ) async throws -> MoviePilotMediaItem? {
    guard let candidate, let mp = connection as? MoviePilotServerConnection, !candidate.item.externalIDs.isEmpty else { return nil }
    guard let detail = try await mp.client.detail(candidate.id.itemID, forceRefresh: true) else { throw PlaybackError.notFound }
    return detail
  }

  /// 分页未读全时，Emby 的页外副本可能仅靠旧编号补入。Vyo 的库编号也可能在换库后复用。
  /// 只核实选中的那一份，不重扫整剧。首选走记忆自己的归属复核。
  private func verifySelectedCopy(
    _ file: EpisodeFileCandidate, in index: ServerEpisodeIndex, context: EpisodePlaybackContext,
    on connection: any MediaServerConnection
  ) async throws {
    let copy: String
    let valid: Bool
    if let mp = connection as? MoviePilotServerConnection,
      MediaServerType(rawValue: mp.client.server.type.lowercased()) == .vyo {
      guard let owner = file.ownerID else { throw PlaybackError.notFound }
      copy = owner
      let key = PlaybackItemCache.Key(server: mp.client.server, itemID: copy)
      let known = mp.client.scope.items.cachedDetail(for: key)
      do {
        guard let series = try await serverPool.currentItem(copy, on: connection), series.kind == .series,
          series.id == copy else { throw PlaybackError.notFound }
        valid = context.expected.accepts(series, strict: false)
      } catch let error as APIError {
        guard case .httpStatus(502...504, _, _) = error, let known,
          known.id == copy, context.verifiesCopy(known) == true else { throw error }
        valid = true
      }
    } else if connection is EmbyServerConnection, index.copyCoverage.searched != nil, let owner = file.ownerID {
      copy = owner
      guard let series = try await serverPool.currentItem(copy, on: connection), series.id == copy,
        let matches = context.verifiesCopy(series) else { throw PlaybackError.notFound }
      valid = matches
    } else {
      return
    }
    try scope.check()
    try serverPool.checkDestination(file.destination)
    guard valid else {
      rejectCopy(copy, series: context.tmdbID, on: file.destination)
      throw PlaybackError.episodeUnavailable("整剧编号已变化，请重新核对媒体库")
    }
  }

  private static var recoveryDateChanged: PlaybackError {
    .episodeUnavailable("无法根据文件详情的播出日期确认这一集，请打开单集面板确认")
  }

  private func verifiedFile(
    _ candidate: EpisodeFileCandidate, in index: ServerEpisodeIndex, on connection: any MediaServerConnection,
    saved: EpisodeFileMemory.Record? = nil, detail: MoviePilotMediaItem? = nil, forCard: Bool = false
  ) async throws -> ServerMediaItem {
    let item: ServerMediaItem?
    if let detail, let mp = connection as? MoviePilotServerConnection {
      // 详情先于索引读取，按索引重建后这份文件的最新映射复核。
      item = scope.items.covering(detail, on: mp.client.server).item()
    } else {
      item = try await serverPool.currentItem(candidate.id.itemID, on: connection)
    }
    guard let item, item.kind == .episode, item.hasFile, item.id == candidate.id.itemID else { throw PlaybackError.notFound }
    try scope.check()
    try serverPool.checkDestination(candidate.destination)
    let listed = candidate.item
    let fresh = connection.playbackDetail(item, matching: listed)
    if let owner = fresh.seriesID, let expected = candidate.ownerID, owner != expected {
      if let saved { fileMemory?.remove(saved, policy: .maintenance) }
      throw PlaybackError.notFound
    }
    guard listed.seasonNumber == fresh.seasonNumber, listed.episodeNumber == fresh.episodeNumber,
      listed.episodeNumberEnd == fresh.episodeNumberEnd, listed.path == nil || listed.path == fresh.path
    else { throw PlaybackError.notFound }
    // 未确认的合并集只核实文件本身，不能拿后续集的编号要求首集文件通过核对。
    let judgement = index.judgement(
      of: candidate.item, as: candidate.match?.possibleCombined == true ? nil : candidate.episode, forCard: forCard)
    switch ServerEpisodeIndex.admit(fresh, as: judgement) {
    case .same: break
    case .recoveryDateConflict: throw Self.recoveryDateChanged
    default: throw PlaybackError.notFound
    }
    let result = fresh.admitted(as: judgement)
    if !candidate.confirmed, result.seriesID == nil, candidate.ownerID == nil { throw PlaybackError.notFound }
    return result
  }

  /// 只查这个入口实际用到的集。同集多份按确认时间倒序，当前副本读不到时保留记录。
  private func applyingMemory(
    to original: ServerEpisodeIndex, for ids: Set<Int>, context: EpisodePlaybackContext,
    on connection: any MediaServerConnection, progress: PlaybackProgressRead? = nil, forceRefresh: Bool = false,
    recovery: RefreshRound? = nil
  ) async throws -> ServerEpisodeIndex {
    guard !ids.isEmpty, let memory = fileMemory,
      let server = serverPool.currentServer(named: connection.serverName) else { return original }
    let saved = memory.records(for: context.tmdbID)
    let relevant = saved.enumerated().filter { ids.contains($0.element.episode) && $0.element.server == server.name }
    guard !relevant.isEmpty,
      let owner = try await serverPool.memoryOwner(for: server, on: connection, restoring: relevant.map(\.element.memoryOwner))
    else { return original }
    var index = original
    // 起播和续播要在选服前核实已保存的文件。只供核实首选，其他找回候选仍在原生副本之后尝试。
    var recovered: ServerEpisodeIndex?
    var seriesChecks: [String: Bool] = [:]
    typealias Record = EpisodeFileMemory.Record
    var verified: [Int: (order: Int, saved: Record, current: Record, item: ServerMediaItem,
                         evidence: EpisodeGroupRecovery.Evidence?)] = [:]
    for (order, record) in relevant.reversed() where record.belongs(to: owner) {
      guard verified[record.episode] == nil else { continue }
      if let recovery, recovered == nil, original.unplacedFiles.contains(where: {
        $0.id == record.item && $0.seriesID == record.copy
      }), !original.episodeIDs.contains(record.episode) {
        recovered = try await recover(original, context: context, round: recovery, reads: nil, seeking: ids)
      }
      let matchIndex = recovered ?? original
      guard let candidate = matchIndex.candidates(for: record.episode, series: record.series, on: server)
          .first(where: { $0.id.itemID == record.item && $0.item.seriesID == record.copy })
      else { continue }
      if seriesChecks[record.copy] == nil {
        seriesChecks[record.copy] = false
        let series: ServerMediaItem?
        do {
          series = try await serverPool.currentItem(record.copy, on: connection)
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          continue
        }
        try scope.check()
        try serverPool.checkDestination(server.destination)
        guard let series, series.id == record.copy, let matches = context.verifiesCopy(series) else { continue }
        guard matches else {
          index.excludeSeriesCopy(record.copy)
          memory.remove(record, policy: .maintenance)
          rejectCopy(record.copy, series: record.series, on: server.destination)
          continue
        }
        seriesChecks[record.copy] = true
      }
      guard seriesChecks[record.copy] == true else { continue }
      do {
        let fresh = try await verifiedFile(candidate, in: matchIndex, on: connection, saved: record)
        try scope.check()
        try serverPool.checkDestination(server.destination)
        // 续播标题只用选中副本自己的分卷和本机待写进度。卡片在确定展示文件后另行批量合并。
        let item = try await progress?.includingParts(
          fresh, on: connection, workTMDBID: context.tmdbID, forceRefresh: forceRefresh) ?? candidate.item
        guard let current = EpisodeFileMemory.Record(candidate, owner: owner, fresh: fresh),
          current.verifies(record) else { continue }
        verified[record.episode] = (order, record, current, item, matchIndex.recoveryEvidence[item.id])
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
      }
    }
    // 同一批文件共享绑定检查，等整批复核完成后再发布，避免中途换绑或撤销首选。
    guard !verified.isEmpty,
      try await serverPool.memoryOwner(for: server, on: connection, restoring: relevant.map(\.element.memoryOwner)) == owner else { return index }
    let remaining = memory.records(for: context.tmdbID)
    for (episode, result) in verified where remaining.contains(result.saved) {
      guard result.evidence?.verified != false else { continue }
      memory.strengthen(result.saved, with: result.current)
      index.recoveryEvidence[result.item.id] = result.evidence
      index.preferVerified(result.item, for: episode, order: result.order, recovered: recovered)
    }
    return index
  }

  func setRemembered(
    _ candidate: EpisodeFileCandidate, context: EpisodePlaybackContext, episode: MoviePilotEpisode, remember: Bool
  ) async throws {
    guard candidate.series == context.tmdbID, candidate.episode == episode.tmdbEpisodeID,
      let memory = fileMemory, let profile = memory.data.preferencePartitionID else { throw PlaybackError.notFound }
    let before = memory.records(for: candidate.series)
    let relevant = before.filter {
      $0.server == candidate.id.server && $0.episode == candidate.episode && $0.copy == candidate.item.seriesID
    }
    typealias Selection = (EpisodeFileMemory.Record, EpisodeGroupRecovery.Evidence?)
    let (chosen, evidence) = try await serverPool.withCatalog { catalog -> Selection in
      let server = try catalog.serverForDirectItem(named: candidate.id.server, destination: candidate.destination)
      return try await self.serverPool.withConnection(to: server) { connection in
        guard let owner = try await self.serverPool.memoryOwner(
          for: server, on: connection, restoring: relevant.map(\.memoryOwner), presentedInstance: candidate.presentedInstance)
        else { throw PlaybackError.episodeUnavailable("暂时无法核实媒体服务器账号，本集的首选文件未变") }
        let previous = relevant.first { $0.owner == owner.key }
        if let expected = candidate.presentedInstance ?? previous?.instance, owner.instance != expected {
          if owner.instance != nil {
            self.scope.items.invalidate(server: server.identity)
            self.fileChoiceChanged(candidate.series)
            throw PlaybackError.episodeUnavailable("媒体服务器已更换，请重新选择文件")
          }
          throw PlaybackError.episodeUnavailable("暂时无法核实媒体服务器，本集的首选文件未变")
        }
        if !remember {
          guard let entry = relevant.first(where: { $0.belongs(to: owner) && $0.item == candidate.id.itemID })
          else { throw PlaybackError.episodeUnavailable("文件或服务器已变化，本集的首选文件未变") }
          return (entry, nil)
        }
        guard let copy = candidate.item.seriesID,
          let series = try await self.serverPool.currentItem(copy, on: connection),
          series.id == copy, let matches = context.verifiesCopy(series)
        else { throw PlaybackError.episodeUnavailable("无法核实整剧编号，仅可本次选择") }
        try self.scope.check()
        try self.serverPool.checkDestination(server.destination)
        guard matches else {
          self.rejectCopy(copy, series: candidate.series, on: server.destination)
          throw PlaybackError.episodeUnavailable("整剧编号已变化，请重新核对媒体库")
        }
        let detail = try await self.refreshPanelDetail(candidate, on: connection)
        let round = RefreshRound()
        let selected = context.including(candidate)
        let native = try await self.episodeIndex(
          selected, on: connection, policy: catalog.itemIDPolicy(on: server.name, for: context),
          refresh: round, target: episode)
        let index = try await self.recoverIfNeeded(native, for: [candidate.episode], context: selected, round: round,
          targets: [episode])
        guard let current = index.candidates(for: candidate.episode, series: context.tmdbID, on: server)
          .first(where: candidate.stillMatches) else { throw PlaybackError.notFound }
        let fresh = try await self.verifiedFile(current, in: index, on: connection, detail: detail)
        guard try await self.serverPool.memoryOwner(for: server, on: connection) == owner,
          let entry = EpisodeFileMemory.Record(current, owner: owner, fresh: fresh) else {
          throw PlaybackError.episodeUnavailable("文件归属或编号不明确，仅可本次选择")
        }
        return (entry, index.recoveryEvidence[fresh.id])
      }
    }
    try scope.check()
    try serverPool.checkDestination(candidate.destination)
    try evidence?.check()
    guard memory.data.preferencePartitionID == profile, before == memory.records(for: candidate.series),
      remember ? memory.remember(chosen) : memory.remove(chosen, policy: .userIntent)
    else { throw PlaybackError.episodeUnavailable("未能保存本集的首选文件，请重新核对") }
    fileChoiceChanged(candidate.series)
  }

  /// 详情页「继续播放」一次判断要的服务器数据（见 `seriesContinuation`）。
  struct SeriesContinuationRead {
    let progress: SeriesProgress
    let lookups: [ServerEpisodeLookup]
    let destinations: [String: PlaybackServer.Destination]
    let choice: SeriesContinuation.Choice?
    /// 只有先决定按原文件播、再为它补齐队列时才携带。按集找下一集始终要核对目标编号。
    var originalFile: EpisodeFileJudgement?
    /// 仅在本轮查找确认原整剧已失效时提供。
    var replacement: MediaServerItemRef?
  }

  /// 按完成顺序消费，目录顺序保留给单集匹配。到期或用户已按播放后，不等待未响应的连接退出。
  private func readServers<Value: Sendable>(
    _ servers: [PlaybackServer], timeout: Duration? = nil,
    read: @escaping @MainActor (PlaybackServer, @escaping @Sendable (Value) -> Void) async throws -> Value,
    consume: (Int, Value, Set<String>) async throws -> Bool
  ) async throws {
    guard !servers.isEmpty, let catalog = scope.catalog else { return }
    let (events, results) = AsyncThrowingStream<(Int, Value, final: Bool), Error>.makeStream()
    let workers = servers.enumerated().map { index, server in
      Task { @MainActor in
        do {
          let value = try await read(server) { partial in results.yield((index, partial, final: false)) }
          try Task.checkCancellation()
          results.yield((index, value, final: true))
        } catch { results.finish(throwing: error) }
      }
    }
    let timer = Task {
      try await Task.sleep(for: timeout ?? self.serverReadTimeout)
      results.finish()
    }
    defer {
      timer.cancel()
      results.finish()
      for worker in workers { worker.cancel() }
    }
    var pending = Set(servers.map(\.name))
    for try await (index, value, final) in events {
      try scope.check()
      try serverPool.checkCatalogUnchanged(catalog)
      if final { pending.remove(servers[index].name) }
      if try await consume(index, value, pending) || pending.isEmpty { break }
    }
    try scope.check()
    try serverPool.checkCatalogUnchanged(catalog)
  }

  private static func timedOut(_ server: PlaybackServer) -> ServerEpisodeLookup {
    .failed(server: server.name, message: "未能及时读到“\(server.name)”上的剧集，请重新核对")
  }

  private struct SeriesResult {
    var snapshot: SeriesSnapshot?
    let lookup: ServerEpisodeLookup?

    var watched: ServerMediaItem? { snapshot?.progress.watched }

    // 只有同一轮核实了身份，观看记录才可以改变另一台服务器上已经确定的集号。
    var reliable: Bool {
      guard case .loaded(let index) = lookup, !index.blocksContinuation else { return false }
      guard let watched else { return !index.confirmed.isEmpty }
      guard !index.conflictingFileIDs.contains(watched.id) else { return false }
      return index.confirmed.values.contains { $0.contains { $0.id == watched.id } }
    }

    enum History: Equatable {
      case none
      case selectable
      case sameEpisode(Int)
    }

    /// 日期有反证时，原文件的续播点只能用于已经选定的同一集，不能跨服决定集号。
    var history: History {
      guard let watched else { return .none }
      if reliable { return .selectable }
      guard case .loaded(let index) = lookup, !index.blocksContinuation,
        !index.conflictingFileIDs.contains(watched.id),
        let matches = index.numberMatches[watched.id], let (id, match) = matches.first
      else { return .none }
      if matches.count > 1 {
        // 多个编号必须是同一份文件已核实的覆盖范围，且每一集都没有反证。
        guard index.coverageByFile[watched.id] == Set(matches.keys),
          matches.values.allSatisfy({ !$0.numberingConflict && $0.hasNoContraryEvidence }) else { return .none }
        return .selectable
      }
      guard !match.numberingConflict, !match.requiresManualConfirmation else { return .none }
      return match.hasNoContraryEvidence ? .selectable : .sameEpisode(id)
    }

    func supersedes(
      _ other: SeriesResult, retaining visibleSource: PlaybackServer.Destination?, published: SeriesProgress?, earlier: Bool
    ) -> Bool {
      let hasWatchHistory = history == .selectable
      let otherHasHistory = other.history == .selectable
      let remembered = snapshot?.remembered == true && (watched == nil || hasWatchHistory)
      let otherRemembered = other.snapshot?.remembered == true && (other.watched == nil || otherHasHistory)
      if remembered != otherRemembered { return remembered }
      if hasWatchHistory != otherHasHistory { return hasWatchHistory }
      let date = hasWatchHistory ? watched?.watchState.lastPlayedAt : nil
      let before = otherHasHistory ? other.watched?.watchState.lastPlayedAt : nil
      if let date, let before, date != before { return date > before }
      if reliable != other.reliable { return reliable }
      // 只有尚未展示的同等结果按目录顺序打平。回前台时还要保留上轮可见的续播来源。
      if let visibleSource, hasWatchHistory {
        if other.snapshot?.server.destination == visibleSource { return false }
        if snapshot?.server.destination == visibleSource { return true }
      }
      if other.snapshot?.progress == published { return false }
      if (date != nil) != (before != nil) { return date != nil }
      return earlier
    }
  }

  typealias OrderHistory = (SeriesContinuation.WatchHistory) async throws -> PlaybackEpisodeProgress.Reached?

  /// 临时判断只查影响当前进度的季，跨季搜索等进度来源确定后再做。
  typealias ChooseEpisode = (SeriesProgress, [ServerEpisodeLookup], _ provisional: Bool) async throws -> SeriesContinuation.Choice?

  /// 先用已经确认的集开放播放。没有命中上次观看的服务器时，继续比较后台返回的观看时间。
  private func progressiveContinuation(
    _ context: EpisodePlaybackContext, catalog: PlaybackServerCatalog, forceRefresh: Bool,
    visibleSource: PlaybackServer.Destination?,
    reads: MoviePilotReads, refresh: RefreshRound, onAvailability: (PlaybackCoordinator.HeaderAvailability) -> Void,
    onDecision: (SeriesContinuationRead) -> Bool,
    orderHistory: OrderHistory, choose: ChooseEpisode,
    prefetch: (SeriesProgress, MoviePilotReads) async -> Void
  ) async throws -> SeriesContinuationRead? {
    let servers = catalog.playable(preferring: context.libraryItem?.server)
    let last = fileMemory?.lastServer(for: context.tmdbID)
    // 回前台时先核对按钮上这集的进度来源。只等原目标，不能把同名新服务器当成它。
    let visible = servers.first { $0.destination == visibleSource }?.name
    let progressRead = reporter.progressRead
    var lookups = servers.map(Self.timedOut).map(Optional.some)
    var winner: (result: SeriesResult, index: Int)?
    var replacement: MediaServerItemRef?
    var serversWithHistory = Set<String>()
    var sameEpisodeResumes: [Int: (progress: SeriesProgress, rank: (Int, Int, Int))] = [:]
    var published: (progress: SeriesProgress, server: String)?
    var currentDecision: SeriesContinuationRead?
    var prefetched = false
    guard let initial = scope.catalog else { throw CancellationError() }
    func prepare(_ progress: SeriesProgress) async {
      guard !prefetched else { return }
      await prefetch(progress, reads)
      prefetched = true
    }
    func resolve(_ snapshot: SeriesSnapshot, provisional: Bool) async throws -> SeriesContinuationRead {
      await prepare(snapshot.progress)
      let decision = try await resolveContinuation(
        context, snapshot: snapshot, lookups: lookups.compactMap { $0 }, catalog: catalog,
        round: refresh, reads: reads, retaining: published?.progress == snapshot.progress ? published?.server : nil,
        provisional: provisional, choose: choose)
      guard !snapshot.remembered, snapshot.progress.lastWatched == nil,
        case .start(let episode, _) = decision.choice, let id = episode.tmdbEpisodeID,
        let progress = sameEpisodeResumes[id]?.progress,
        EpisodeAvailability.rememberedFile(id, lookups: decision.lookups) == nil,
        let choice = try await choose(progress, decision.lookups, provisional), choice.targetEpisodeID == id
      else { return decision }
      return SeriesContinuationRead(
        progress: progress, lookups: decision.lookups, destinations: decision.destinations, choice: choice)
    }
    try await readServers(servers) { server, _ -> SeriesResult in
      do {
        guard let snapshot = try await self.seriesSnapshot(
          context, on: server, in: catalog, progressRead: progressRead, forceRefresh: forceRefresh, last: last)
        else { return SeriesResult(snapshot: nil, lookup: nil) }
        if snapshot.progress.watched != nil { serversWithHistory.insert(server.name) }
        let lookup = try await self.episodeLookup(
          context, from: snapshot, refresh: refresh, reads: reads)
        return SeriesResult(snapshot: snapshot, lookup: lookup)
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        return SeriesResult(snapshot: nil, lookup: .failed(server: server.name, message: PlaybackError.message(for: error)))
      }
    } consume: { index, incoming, pending in
      var result = incoming
      // 新结果到达后需要用完整索引收尾，不能把先前占位的超时当成最终结果。
      currentDecision = nil
      lookups[index] = result.lookup
      if var snapshot = result.snapshot {
        if let original = context.libraryItem, original.server == snapshot.server.name,
          snapshot.series.failures.isEmpty, !snapshot.series.copies.contains(where: { $0.id == original.itemID }) {
          replacement = snapshot.libraryItem
        }
        if winner == nil { onAvailability(.available(snapshot.libraryItem)) }
        // 同一轮按完成顺序消费各服结果，共用详情页已经在读的集表。比较时间、可信度和发布按钮都用同一份进度。
        if let original = snapshot.progress.watched, case .loaded(let source) = result.lookup,
          let history = SeriesContinuation.WatchHistory(original: original, index: source), history.files.count > 1 {
          await prepare(snapshot.progress)
          snapshot.progress.orderedWatch = try await orderHistory(history)
          try self.scope.check()
          try self.serverPool.checkCatalogUnchanged(initial)
          result.snapshot = snapshot
        }
        if case .sameEpisode(let id) = result.history, snapshot.progress.upNext?.resumes == true {
          // 只在同一集内比较已核实的实播来源、按钮上的续播来源和目录顺序。
          let rank = (snapshot.remembered ? 0 : 1, snapshot.server.destination == visibleSource ? 0 : 1, index)
          if sameEpisodeResumes[id].map({ rank < $0.rank }) ?? true {
            sameEpisodeResumes[id] = (snapshot.progress, rank)
          }
        }
        if winner.map({ result.supersedes(
          $0.result, retaining: visibleSource, published: published?.progress, earlier: index < $0.index)
        }) ?? true {
          winner = (result, index)
        }
      }
      guard let winner = winner?.result, let snapshot = winner.snapshot, !pending.isEmpty, winner.reliable,
        published?.progress != snapshot.progress, snapshot.series.gaps.isEmpty,
        last.map({ !pending.contains($0.server) }) ?? true,
        snapshot.remembered || visible.map(pending.contains) != true else { return false }
      let decision = try await resolve(snapshot, provisional: true)
      try self.scope.check()
      try self.serverPool.checkCatalogUnchanged(initial)
      let episode: MoviePilotEpisode
      switch decision.choice {
      case .play(let target, _, let resume, let covered):
        guard covered.isEmpty, resume == nil || resume?.id == winner.watched?.id else { return false }
        episode = target
      case .start(let target, let season):
        // 按播放会锁定当前选择。已读到观看记录时，等它的文件核对完再发布未看副本的首集。
        // 未返回观看记录的慢服务器仍不阻塞起播。
        guard season.first == target,
          snapshot.remembered || winner.watched != nil || pending.isDisjoint(with: serversWithHistory)
        else { return false }
        episode = target
      default: return false
      }
      guard EpisodeAvailability.resolve(episode, lookups: decision.lookups).isPlayable,
        let selected = EpisodeAvailability.serverFile(episode, lookups: decision.lookups),
        !decision.lookups.contains(where: { lookup in
          guard case .loaded(let index) = lookup, index.serverName == selected.server else { return false }
          return (index.coverageByFile[selected.item.id]?.count ?? 0) > 1
        }),
        self.fileMemory?.records(for: context.tmdbID).contains(where: {
          $0.episode == episode.tmdbEpisodeID && pending.contains($0.server)
        }) != true else { return false }
      published = (snapshot.progress, selected.server)
      currentDecision = decision
      return !onDecision(decision) || snapshot.remembered
    }
    guard let snapshot = winner?.result.snapshot else {
      // 只有每台都确认没有这部剧才能撤掉入口。读取失败时沿用入库线索，按播放可重新核对。
      onAvailability(lookups.allSatisfy { $0 == nil } ? .unavailable : .retryable)
      return nil
    }
    var final: SeriesContinuationRead
    if let currentDecision { final = currentDecision }
    else { final = try await resolve(snapshot, provisional: false) }
    // nil 表示该服已确认无此剧。超时、未完成和读取失败都有独立的占位结果。
    if let index = servers.firstIndex(where: { $0.name == context.libraryItem?.server }), lookups[index] == nil {
      replacement = snapshot.libraryItem
    }
    final.replacement = replacement
    return final
  }

  /// 目录变化时，从选观看记录的服务器重新开始，不混用两轮结果。
  /// 观看记录那台直接用同一批集建索引，不进缓存。其他服务器走集索引缓存。
  /// 等集索引时详情页可并行预读相关的季。MoviePilot 的集列表、季列表在一次判断里只读一次，
  /// 连同失败和空结果也由详情页和集索引共用；重试时第一次读跳过缓存。
  func seriesContinuation(
    _ context: EpisodePlaybackContext, forceRefresh: Bool = false, visibleSource: PlaybackServer.Destination? = nil,
    onAvailability: (PlaybackCoordinator.HeaderAvailability) -> Void = { _ in },
    onDecision: ((SeriesContinuationRead) -> Bool)? = nil,
    orderHistory: OrderHistory = { _ in nil }, choose: ChooseEpisode = { _, _, _ in nil },
    prefetch: (SeriesProgress, MoviePilotReads) async -> Void = { _, _ in }
  ) async -> SeriesContinuationRead? {
    let reads = MoviePilotReads(scope: scope, context: context, forced: forceRefresh)
    let refresh = RefreshRound(forced: forceRefresh)
    var opened = false
    func resetProvisionalTarget() {
      if opened {
        opened = false
        onAvailability(.rechecking)
      }
    }
    let result: SeriesContinuationRead? = try? await serverPool.withCatalog { catalog in
      resetProvisionalTarget()
      if catalog.playable.count > 1, let onDecision {
        return try await self.progressiveContinuation(
          context, catalog: catalog, forceRefresh: forceRefresh, visibleSource: visibleSource,
          reads: reads, refresh: refresh, onAvailability: { state in
            if case .available = state { opened = true }
            onAvailability(state)
          }, onDecision: onDecision, orderHistory: orderHistory, choose: choose, prefetch: prefetch)
      }
      guard let snapshot = try await self.firstSeries(
        context, in: catalog, forceRefresh: forceRefresh, onMissing: onAvailability) else { return nil }
      opened = true
      onAvailability(.available(snapshot.libraryItem))
      async let lookups = self.episodeLookups(
        context, catalog: catalog, refresh: refresh, reads: reads, snapshot: snapshot)
      await prefetch(snapshot.progress, reads)
      return try await self.resolveContinuation(
        context, snapshot: snapshot, lookups: lookups, catalog: catalog, round: refresh, reads: reads, choose: choose)
    }
    if result == nil { resetProvisionalTarget() }
    return result
  }

  private func resolveContinuation(
    _ context: EpisodePlaybackContext, snapshot: SeriesSnapshot, lookups: [ServerEpisodeLookup],
    catalog: PlaybackServerCatalog, round: RefreshRound, reads: MoviePilotReads, retaining server: String? = nil,
    provisional: Bool = false, choose: ChooseEpisode
  ) async throws -> SeriesContinuationRead {
    let forceRefresh = round.forced
    var loaded = lookups
    // 同一进度下沿用已展示的可靠文件，避免仅因目录靠前的服务器迟到就换台。
    // 本集首选、本人续播文件和编号确认仍由原匹配规则决定。
    let preferred = snapshot.remembered ? snapshot.server.name : server
    if let preferred, let position = loaded.firstIndex(where: { $0.serverName == preferred }), position > 0 {
      let own = loaded.remove(at: position)
      loaded.insert(own, at: 0)
    }
    var progress = snapshot.progress
    var choice = try await choose(progress, loaded, provisional)
    if context.episodeGroup == nil, snapshot.series.gaps.contains(where: { $0.kind == .possibleNextPage }),
      let offset = loaded.firstIndex(where: { $0.serverName == snapshot.server.name }) {
      var episodes = snapshot.series.episodes
      var checkedSeasons = Set<Int>()
      for _ in 0..<Self.continuationSupplementLimit {
        // 别服有下一集时仍要先核实观看进度所在的服务器。
        guard let target = choice?.continuationEpisode, progress.lastWatched != nil,
          case .loaded(let index) = loaded[offset], !index.supplementalSeasons.isEmpty,
          let id = target.tmdbEpisodeID, !index.episodeIDs.contains(id) else { break }
        let refreshMap = forceRefresh && checkedSeasons.insert(target.seasonNumber).inserted
        let step = try await self.continuationSupplement(
          target, context: context, index: index, snapshot: snapshot, episodes: episodes,
          refreshMap: refreshMap, refreshDetail: forceRefresh)
        guard let step else { break }
        episodes.append(step.file)
        loaded[offset] = .loaded(index.supplementing(target, with: step.file))
        progress = step.progress
        choice = try await choose(progress, loaded, provisional)
      }
    }
    // 观看记录已在选服前核对。仅剩媒体库推荐的未看文件可能还没有目标集。
    if !provisional, case .playServerFile(let file, false, nil) = choice,
      let offset = loaded.firstIndex(where: { $0.serverName == snapshot.server.name }),
      case .loaded(let native) = loaded[offset] {
      let recovered = await recoveringPositions(in: native, context: context, round: round, reads: reads) { $0.id == file.id }
      if let id = recovered.recoveredJudgement(for: file)?.tmdbEpisodeID {
        var updated = loaded
        updated[offset] = .loaded(recovered)
        let proposal = try await choose(progress, updated, false)
        // 目录已收录这份文件时，它也可能是刚看完的大结局之前的旧集。按核实后的顺序从头播。
        // 目录还没有的新集仍保留原文件入口。
        let accepts = switch proposal {
        case .start: true
        case .play(let episode, _, let resume, _): episode.tmdbEpisodeID == id && (resume == nil || resume?.id == file.id)
        default: false
        }
        if accepts {
          loaded = updated
          choice = proposal
        }
      }
    }
    try scope.check()
    // 定位目标和复核该集的记忆共用这一轮目录。换服时由 withCatalog 从观看记录开始重算一次。
    if let id = choice?.targetEpisodeID,
      self.fileMemory?.records(for: context.tmdbID).contains(where: { $0.episode == id }) == true {
      do {
        loaded = try await self.applyingMemory(
          to: loaded, for: [id], context: context, targets: catalog.playable,
          progress: snapshot.read, forceRefresh: forceRefresh, recovery: round)
      } catch PlaybackServerPool.CatalogChange.staleItem {
        // 这里的条目全部来自本轮目录，尚未形成用户的播放请求，重算时不携带旧条目。
        throw PlaybackServerPool.CatalogChange.superseded
      }
      choice = try await choose(progress, loaded, provisional)
    }
    // 已能按单集或实际文件续播时保留原决策。先完成所有服务器及进度来源的页外核对。
    if !provisional, case .openPanel(let target) = choice, let id = target.tmdbEpisodeID,
      !loaded.contains(where: { if case .loaded(let index) = $0 { return index.episodeIDs.contains(id) }; return false }) {
      let fallback = try await recoverMissing(
        in: loaded, ids: [id], context: context, catalog: catalog, round: round, reads: reads, episodes: [target])
      if fallback != loaded {
        loaded = fallback
        choice = try await choose(progress, loaded, false)
      }
    }
    // 只有本人实际看到一半的文件才允许退回原文件续播。完播后的下一集必须按目标集复核。
    var originalFile: EpisodeFileJudgement?
    if case .play(let episode, _, let resume?, _) = choice, resume.watchState.resumes,
      case .loaded(let index) = loaded.first(where: { $0.serverName == progress.serverName }),
      let target = index.recoveredJudgement(for: resume), target.tmdbEpisodeID == episode.tmdbEpisodeID {
      originalFile = target
    }
    let destinations = Dictionary(catalog.playable.map { ($0.name, $0.destination) }, uniquingKeysWith: { first, _ in first })
    return SeriesContinuationRead(
      progress: progress, lookups: loaded, destinations: destinations, choice: choice, originalFile: originalFile)
  }

  /// 只把同服、同轮核实的补查文件加入观看记录。补查失败时保留原先的播放或面板入口。
  private func continuationSupplement(
    _ target: MoviePilotEpisode, context: EpisodePlaybackContext, index: ServerEpisodeIndex,
    snapshot: SeriesSnapshot, episodes: [ServerMediaItem], refreshMap: Bool, refreshDetail: Bool
  ) async throws -> (file: ServerMediaItem, progress: SeriesProgress)? {
    try await serverPool.withConnection(to: snapshot.server) { connection in
      guard let mp = connection as? MoviePilotServerConnection else { return nil }
      do {
        let file = try await mp.client.verifiedSupplement(
          target, series: context.tmdbID, in: index.supplementalSeasons,
          refreshMap: refreshMap, refreshDetail: refreshDetail
        ) {
          self.continuationInvalidations.send(.init(series: context.tmdbID, incompleteSources: [snapshot.server.destination]))
        }
        guard let file else { return nil }
        let resolved = try await snapshot.read.includingParts(
          file, on: connection, workTMDBID: context.tmdbID, forceRefresh: refreshDetail)
        return (resolved, Self.seriesProgress(server: snapshot.server, episodes: episodes + [resolved], connection: connection))
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        try self.scope.check()
        return nil
      }
    }
  }

  /// 在每台可播放的服务器上读这部剧的集索引，单台失败只记在它自己的结果里。各台互不依赖，同时读；
  /// 结果按服务器顺序排（所属服务器在前，第一台有的为准）。任一读取取消时整份判断失效。
  /// `forceRefresh` 时各台都重读，这部剧的整理记录只重读一次，各台共用（见 `RefreshRound`），MoviePilot 的集列表、
  /// 季列表也每个只重读一次（见 `MoviePilotReads`）。给了 `refresh`、`reads` 时用它们（同一次判断里的别处也在用）。
  private func episodeLookups(
    _ context: EpisodePlaybackContext, catalog: PlaybackServerCatalog,
    excluding excluded: String? = nil, forceRefresh: Bool = false, refresh: RefreshRound? = nil,
    reads: MoviePilotReads? = nil, snapshot: SeriesSnapshot? = nil, checking target: MoviePilotEpisode? = nil,
    remembering ids: Set<Int> = [], only servers: Set<String>? = nil, recheckingSource: String? = nil,
    progressive: Bool = false,
    onUpdate: ([ServerEpisodeLookup], Set<String>) async throws -> Void = { _, _ in }
  ) async throws -> [ServerEpisodeLookup] {
    let targets = catalog.playable(preferring: context.libraryItem?.server)
      .filter { $0.name != excluded && servers?.contains($0.name) != false }
    let round = refresh ?? RefreshRound(forced: forceRefresh)
    let reads = reads ?? (forceRefresh ? MoviePilotReads(scope: scope, context: context, forced: true) : nil)
    @MainActor @Sendable
    func lookup(_ server: PlaybackServer, partial: PartialIndex? = nil) async throws -> ServerEpisodeLookup {
      if let snapshot, snapshot.server == server, let reads {
        return try await self.episodeLookup(context, from: snapshot, refresh: round, reads: reads)
      }
      return try await self.episodeLookup(
        context, on: server, policy: catalog.itemIDPolicy(on: server.name, for: context),
        refresh: server.name == recheckingSource ? RefreshRound() : round, reads: reads, checking: target, partial: partial)
    }
    if (progressive && targets.count > 1) || servers != nil || round.panel != nil {
      var results = Array<ServerEpisodeLookup?>(repeating: nil, count: targets.count)
      try await readServers(targets, timeout: round.panel?.remaining) { server, publish -> ServerEpisodeLookup in
        let records = round.panel == nil ? [] : self.fileMemory?.records(for: context.tmdbID).filter {
          $0.server == server.name && ids.contains($0.episode)
        } ?? []
        // 清单和首选复核分别推进。只有最新清单的复核结果可以回填，不能让慢详情阻塞下一个副本。
        var verification: Task<Void, Never>?
        defer { verification?.cancel() }
        let index = try await lookup(server) { partial in
          verification?.cancel()
          publish(.loaded(partial))
          guard records.contains(where: { record in
            partial.candidates(for: record.episode, series: record.series, on: server).contains {
              $0.id.itemID == record.item && $0.item.seriesID == record.copy
            }
          }) else { return }
          verification = Task { @MainActor in
            guard let checked = try? await self.applyingMemory(
              to: [.loaded(partial)], for: ids, context: context, targets: [server], panel: round.panel
            ).first, case .loaded = checked, !Task.isCancelled else { return }
            publish(checked)
          }
        }
        verification?.cancel()
        return try await self.applyingMemory(
          to: [index], for: ids, context: context, targets: [server], panel: round.panel,
          recovery: servers == nil ? nil : round)[0]
      } consume: { position, result, pending in
        results[position] = result
        // 面板拿到最后一台的文件也立即开放选择，不让整季的分卷进度挡住这一集。
        if !pending.isEmpty || round.panel != nil {
          try await onUpdate(results.compactMap { $0 }, pending)
        }
        return false
      }
      // 尚未结束的服务器可能已经交付过部分副本。
      return zip(targets, results).map { $1 ?? Self.timedOut($0) }
    }
    var lookups = [ServerEpisodeLookup?](repeating: nil, count: targets.count)
    try await withThrowingTaskGroup(of: (Int, ServerEpisodeLookup).self) { group in
      for position in targets.indices {
        group.addTask { (position, try await lookup(targets[position])) }
      }
      for try await result in group {
        lookups[result.0] = result.1
      }
    }
    try scope.check()
    return try await applyingMemory(to: lookups.compactMap { $0 }, for: ids, context: context, targets: targets)
  }

  private func applyingMemory(
    to original: [ServerEpisodeLookup], for ids: Set<Int>, context: EpisodePlaybackContext, targets: [PlaybackServer],
    progress: PlaybackProgressRead? = nil, forceRefresh: Bool = false, panel: PlaybackPanelRead? = nil,
    recovery: RefreshRound? = nil
  ) async throws -> [ServerEpisodeLookup] {
    guard !ids.isEmpty, let saved = fileMemory?.records(for: context.tmdbID), !saved.isEmpty else { return original }
    let servers = Set(saved.filter { ids.contains($0.episode) }.map(\.server))
    var lookups = original
    for position in lookups.indices {
      guard case .loaded(let index) = lookups[position], servers.contains(index.serverName),
        let server = targets.first(where: { $0.name == index.serverName }) else { continue }
      do {
        let checked = try await serverPool.withConnection(to: server, panel: panel) { connection in
          try await self.applyingMemory(
            to: index, for: ids, context: context, on: connection, progress: progress, forceRefresh: forceRefresh,
            recovery: recovery)
        }
        lookups[position] = .loaded(checked)
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        try scope.check()
        lookups[position] = .failed(server: server.name, message: PlaybackError.message(for: error))
      }
    }
    try scope.check()
    return lookups
  }

  /// 试看的这一集整理好了：叫媒体服务器马上入库，不等它自己发现新文件。按位置刷新时照 MoviePilot 的媒体库刷新：
  /// 已有这部剧的服务器只刷新这部剧；哪台都还没有时，刷新整理后的文件所在的媒体库（见 `MediaLibraryScan`）；
  /// 也对不上（比如 Docker 里两边挂载的路径不同）时，和试看的 `.everything` 兜底一样刷新可管理的库。
  /// 所属服务器不能管理时，只刷新其他库上核实过的副本。
  /// 只等服务器受理，不等扫描完成；哪台连不上或报错只记日志，不影响别的服务器。
  func requestLibraryScan(context: EpisodePlaybackContext, scope: LibraryScanRequest) async {
    let plan: [Scan]
    do {
      plan = try await serverPool.withLibraryTargets(preferring: context.libraryItem?.server) { servers, catalog, complete in
        try await self.scanPlan(for: context, scope: scope, targets: servers, catalog: catalog, allowFullFallback: complete)
      }
    } catch {
      if !(error is CancellationError) {
        Logger.warning("[Playback] 叫媒体服务器入库前查找目标失败: \(PlaybackError.message(for: error))")
      }
      return
    }
    // 整轮重试限于上面的定位阶段。提交过的刷新不能因其他服务器改了配置而重放。
    for scan in plan {
      guard self.scope.canContinue else { return }
      do {
        guard try await scan.perform() else {
          Logger.info("[Playback] “\(scan.serverName)”不支持叫它入库，跳过")
          continue
        }
        Logger.info("[Playback] 已叫“\(scan.serverName)”入库（\(Self.describe(scan.request))）")
      } catch {
        guard !(error is CancellationError), self.scope.canContinue else { return }
        Logger.warning("[Playback] 媒体库扫描（\(scan.serverName)）：\(PlaybackError.message(for: error))")
      }
    }
  }

  private typealias Scan = PlaybackServerPool.LibraryRefresh

  private func scanPlan(
    for context: EpisodePlaybackContext, scope: LibraryScanRequest, targets: [PlaybackServer],
    catalog: PlaybackServerCatalog, allowFullFallback: Bool
  ) async throws -> [Scan] {
    func wholeLibraries(_ servers: [PlaybackServer]) throws -> [Scan] {
      try servers.map { try serverPool.libraryRefresh(.all, on: $0) }
    }
    // 先确认管理能力，再查副本。不能管理或已经替换的所属服务器不能触发其他库的整库扫描。
    let owner = context.libraryItem?.server
    var reached: [PlaybackServer] = []
    var series: [Scan] = []
    for server in targets {
      do {
        let scans = try await serverPool.withConnection(to: server) { connection -> [Scan]? in
          guard Self.libraryManager(connection) != nil else { return nil }
          guard case .located = scope else { return [] }
          let copies = try await self.seriesCopies(
            context, on: connection, policy: catalog.itemIDPolicy(on: server.name, for: context)).items
          return try copies.map {
            try self.serverPool.libraryRefresh(.series(id: $0.id), on: server, selectedBy: connection)
          }
        }
        guard let scans else { continue }
        series += scans
        reached.append(server)
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        Logger.warning("[Playback] 叫“\(server.name)”入库前查找这部剧失败: \(PlaybackError.message(for: error))")
      }
    }
    if !series.isEmpty { return series }
    if let owner, !reached.contains(where: { $0.name == owner })
      || catalog.itemIDPolicy(on: owner, for: context) == .externalOnly { return [] }
    guard case .located(let file) = scope else { return try wholeLibraries(reached) }
    var libraries: [Scan] = []
    for server in reached {
      do {
        let scan = try await serverPool.withConnection(to: server) { connection -> Scan? in
          guard let library = Self.libraryManager(connection) else {
            Logger.info("[Playback] “\(server.name)”不支持读取媒体库，跳过按媒体库刷新")
            return nil
          }
          let folders = try await library.libraryFolders()
          guard let id = MediaLibraryScan.library(for: file, in: folders) else { return nil }
          return try self.serverPool.libraryRefresh(.library(id: id), on: server, selectedBy: connection)
        }
        if let scan { libraries.append(scan) }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        Logger.warning("[Playback] 叫“\(server.name)”入库前读取媒体库失败: \(PlaybackError.message(for: error))")
      }
    }
    // 排除了新加、移除或换址的服务器，不能据此认定哪台都没有而扩大为整库刷新。
    return libraries.isEmpty && allowFullFallback ? try wholeLibraries(reached) : libraries
  }

  private static func describe(_ scope: MediaLibraryRefreshScope) -> String {
    switch scope {
    case .series: "这部剧"
    case .library: "所在的媒体库"
    case .all: "整个库"
    }
  }

  /// 这台服务器能不能管理媒体库（列库、刷新）。不能时按“这台不支持”处理，不当成播放失败。
  private static func libraryManager(_ connection: any MediaServerConnection) -> (any MediaLibraryManaging)? {
    connection as? any MediaLibraryManaging
  }

  /// 一台服务器上这部剧的集索引；取消交给调用方终止整份判断。失败的说明已写明服务器和那一步（见 `MediaServerError`）。
  private typealias PartialIndex = @MainActor @Sendable (ServerEpisodeIndex) -> Void

  private func episodeLookup(
    _ context: EpisodePlaybackContext, on server: PlaybackServer, policy: PlaybackServerCatalog.ItemIDPolicy,
    refresh: RefreshRound?, reads: MoviePilotReads? = nil, checking target: MoviePilotEpisode? = nil,
    partial: PartialIndex? = nil
  ) async throws -> ServerEpisodeLookup {
    do {
      let index = try await serverPool.withConnection(to: server, panel: refresh?.panel) {
        try await self.episodeIndex(
          context, on: $0, policy: policy, refresh: refresh, reads: reads, target: target, partial: partial)
      }
      return .loaded(index)
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try scope.check()
      return .failed(server: server.name, message: PlaybackError.message(for: error))
    }
  }

  /// 按已经读到的这批集建一台服务器的集索引（见 `seriesContinuation`）。
  private func episodeLookup(
    _ context: EpisodePlaybackContext, from snapshot: SeriesSnapshot,
    refresh: RefreshRound, reads: MoviePilotReads
  ) async throws -> ServerEpisodeLookup {
    let server = snapshot.server, series = snapshot.series
    do {
      let index = try await serverPool.withConnection(to: server) { connection in
        try await Self.loadEpisodeIndex(
          series, on: connection, reads: reads,
          sources: self.episodeSources(context, series: series, on: connection, refresh: refresh, reads: reads))
      }
      let native = index.forDisplay(group: context.episodeGroup)
      // 原生排序里的最后一集可能只是当前编排的中间一集。先找到观看位置，再比较各服进度和计算下一集。
      let resolved = await recoveringPositions(in: native, context: context, round: refresh, reads: reads) {
        $0.watchState.completed || $0.watchState.resumes
      }
      try scope.check()
      return .loaded(resolved)
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try scope.check()
      return .failed(server: server.name, message: PlaybackError.message(for: error))
    }
  }

  /// 同一轮只核对一次编排。只把此次需要定位的文件带回续播索引，其他位置仍先查原生列表。
  private func recoveringPositions(
    in native: ServerEpisodeIndex, context: EpisodePlaybackContext, round: RefreshRound, reads: MoviePilotReads,
    including: (ServerMediaItem) -> Bool
  ) async -> ServerEpisodeIndex {
    let files = native.recoveryInputs.map(\.item).filter(including)
    guard !files.isEmpty,
      let recovered: ServerEpisodeIndex = await PlaybackMetadataLookup.withinTimeout(PlaybackMetadataLookup.timeout, {
        try? await self.recover(native, context: context, round: round, reads: reads, seeking: [])
      }) else { return native }
    var byEpisode: [Int: [ServerEpisodeIndex.UncertainFile]] = [:]
    for file in files {
      guard recovered.recoveredJudgement(for: file)?.recovery?.verified == true,
        let matches = recovered.numberMatches[file.id] else { continue }
      for (id, match) in matches {
        byEpisode[id, default: []].append(.init(item: file, match: match))
      }
    }
    var result = native
    for (id, candidates) in byEpisode {
      result.addRecovered(candidates, for: id, evidence: recovered.recoveryEvidence)
    }
    return result
  }

  /// 一轮强制重读（详情页重试、起播时重读过时的服务器、播完重读当前服务器）。各台服务器的集索引都重读；
  /// 这部剧的整理记录只有第一台用到的那次强制重读，之后各台跟上那次在途的读取或读它刚写进缓存的结果（`CoalescingCache`），
  /// 不必每台都重发一遍、最后只用上一遍。那次重读成功之前缓存里的是这一轮以前的记录，后面的各台不用。
  @MainActor
  private final class RefreshRound {
    let forced: Bool
    let budget: TransferRecordQuery.Budget
    // 无路径的编排提示不能消耗精确路径核对所需的分页额度。
    let hintBudget = TransferRecordQuery.Budget(EpisodeResolver.transferRecordPageLimit)
    var manualGroup: String?
    /// 同一轮面板的中间结果和最终结果共用一次分库核对，包括读取失败。
    var localMissingStatus: EpisodeAvailability?

    /// 只有集列表可以先展示上次核对的记录。续播、队列和起播都要等当前查询。
    let allowsPreview: Bool

    let panel: PlaybackPanelRead?

    init(forced: Bool = true, allowsPreview: Bool = false, panel: PlaybackPanelRead? = nil) {
      self.panel = panel
      self.forced = forced
      self.allowsPreview = allowsPreview
      budget = .init(EpisodeResolver.transferRecordPageLimit)
    }

    private var transferRecordsClaimed = false
    private(set) var transferRecordsRefreshed = false

    nonisolated deinit {}

    /// 这一轮第一次要整理记录时为 true（由它强制重读），之后为 false。
    func claimsTransferRecordRefresh() -> Bool {
      defer { transferRecordsClaimed = true }
      return !transferRecordsClaimed
    }

    func transferRecordRefreshSucceeded() { transferRecordsRefreshed = true }
  }

  /// 普通浏览只复用已核实的条目，只有指定目标缺失才允许发起补查。
  private func supplement(
    _ index: ServerEpisodeIndex, for target: MoviePilotEpisode?, context: EpisodePlaybackContext,
    on connection: any MediaServerConnection, forceRefresh: Bool
  ) async throws -> ServerEpisodeIndex {
    guard let mp = connection as? MoviePilotServerConnection else { return index }
    let result = try await mp.client.supplemented(index, checking: target, context: context, forceRefresh: forceRefresh) {
      continuationInvalidations.send(.init(series: context.tmdbID, incompleteSources: [mp.client.server.destination]))
    }
    try scope.check()
    return result
  }

  /// 一台服务器上这部剧的集索引，缓存 `episodeIndexTTL`，见 `loadEpisodeIndex`。主动刷新时不沿用缓存。
  ///
  /// 缓存键带着这部剧的补查版本（`evidenceVersions`）。读的过程中一轮补查结束了（版本变了），读到的是补查前的结果，
  /// 按新版本再读一次（跟上别人已经发起的新读取）；只有第一次按调用方的要求强制重读。跟了 `evidenceFollowLimit` 次
  /// 版本还在变时抛出读取失败。
  private func episodeIndex(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, policy: PlaybackServerCatalog.ItemIDPolicy,
    refresh: RefreshRound? = nil, reads: MoviePilotReads? = nil,
    target: MoviePilotEpisode? = nil, panelFile: EpisodeFileCandidate? = nil, partial: PartialIndex? = nil
  ) async throws -> ServerEpisodeIndex {
    var refresh = refresh
    for _ in 0..<Self.evidenceFollowLimit {
      let version = evidenceVersions[context.tmdbID] ?? 0
      let index = try await scope.run {
        try await episodeIndex(
          context, on: connection, policy: policy, refresh: refresh, version: version, reads: reads,
          target: target, panelFile: panelFile, partial: partial)
      }
      // 起播可能加入了尚未完成的卡片读取。展示用索引不会进入缓存，等本轮更新再建表。
      if index.usesHistoryPreview && refresh?.allowsPreview != true {
        await transferUpdates[transferKey(context)]?.value
        try scope.check()
        continue
      }
      if evidenceVersions[context.tmdbID] ?? 0 == version {
        let supplemented = try await supplement(
          index, for: target, context: context, on: connection, forceRefresh: refresh?.forced == true)
        if evidenceVersions[context.tmdbID] ?? 0 == version { return supplemented }
      }
      if let round = refresh {
        refresh = RefreshRound(forced: false, panel: round.panel)
      }
    }
    // 补查一直在出新结果（几台服务器的补查先后结束）：不把已知过期的结果交出去，按读取失败处理，稍后重试。
    throw PlaybackError.episodeUnavailable(Self.evidenceUnsettledMessage(server: connection.serverName))
  }

  private func episodeIndex(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, policy: PlaybackServerCatalog.ItemIDPolicy,
    refresh: RefreshRound?, version: Int, reads: MoviePilotReads?, target: MoviePilotEpisode?,
    panelFile: EpisodeFileCandidate?, partial: PartialIndex?
  ) async throws -> ServerEpisodeIndex {
    let partition = transferKey(context)
    let base = [
      connection.cacheIdentity.uuidString, context.seriesLookupKey, policy.rawValue, partition, "evidence\(version)"
    ].joined(separator: "|")
    let panel = refresh?.panel != nil
    let key = IndexKey(series: context.tmdbID, lookup: base, panel: panel)
    // 两种查询不能共用在途请求。强刷时另一种查询的旧结果和旧请求也一并失效。
    if refresh?.forced == true { episodeIndexes.invalidate(IndexKey(series: context.tmdbID, lookup: base, panel: !panel)) }
    func accepts(_ index: ServerEpisodeIndex) -> Bool {
      guard !index.nativeEvidence.values.contains(where: { $0.superseded }) else { return false }
      guard let copy = context.copy,
        self.serverPool.currentServer(named: connection.serverName, destination: copy.destination) != nil else { return true }
      return !index.copyCoverage.missing(copy.id)
    }

    // 选轨、选版绑定面板展示的文件。卡片清单可能早于新文件入库，不能只按集号判断它是否适用。
    let panelKey = IndexKey(series: context.tmdbID, lookup: base, panel: true)
    if refresh == nil, let file = panelFile, file.episode == target?.tmdbEpisodeID,
      let copy = context.copy, copy.id == file.ownerID, copy.destination == file.destination,
      let server = serverPool.currentServer(named: connection.serverName, destination: file.destination),
      let preview = episodeIndexes.cachedValue(for: panelKey), !episodeIndexes.isRefreshFallback(for: panelKey),
      preview.incompleteReason == nil, accepts(preview) {
      func coversFile(_ index: ServerEpisodeIndex) -> Bool {
        let candidates = index.forDisplay(group: context.episodeGroup).candidates(
          for: file.episode, series: context.tmdbID, on: server)
        if !candidates.isEmpty { return candidates.contains(where: file.matchesFile) }
        // 原生索引只保留未归位的文件。复用清单后仍需核对编排和单集详情。
        return file.match?.recovery != nil && index.unplacedFiles.contains {
          $0.id == file.id.itemID && $0.seriesID == copy.id
        }
      }
      if coversFile(preview), episodeIndexes.cachedValue(for: key).map(coversFile) != true {
        return preview.forDisplay(group: context.episodeGroup)
      }
    }
    let native = try await episodeIndexes.value(
      for: key, forceRefresh: refresh?.forced == true, flightGroup: connection.panelRead?.flightGroup,
      acceptsCachedValue: accepts, checkJoinedValue: context.copy != nil, validate: scope.check,
      shouldStore: { [weak self] in self?.transferKey(context) == partition }
    ) {
      [weak self] in
      guard let self else { throw CancellationError() }
      let reads = reads ?? MoviePilotReads(scope: self.scope, context: context, forced: false)
      @MainActor
      func index(_ series: SeriesRead, preview: Bool) async throws -> ServerEpisodeIndex {
        let sources = self.episodeSources(context, series: series, on: connection, refresh: refresh, reads: reads, target: target)
        return try await Self.loadEpisodeIndex(series, on: connection, reads: reads, sources: sources, preview: preview)
      }
      let series = try await self.readSeries(
        context, on: connection, policy: policy, refreshingMaps: refresh?.forced == true
      ) { series in
        guard let partial else { return }
        let current = try await index(series, preview: true)
        try self.scope.check()
        guard (self.evidenceVersions[context.tmdbID] ?? 0) == version, self.transferKey(context) == partition else { return }
        partial(current.forDisplay(group: context.episodeGroup))
      }
      return try await index(series, preview: false)
    }
    return native.forDisplay(group: context.episodeGroup)
  }

  /// 补查与本次面板的原生清单共用截止时间。超时只标记仍未核实的服务器，保留可操作的文件。
  private func recoverForDisplay(
    in native: [ServerEpisodeLookup], ids: Set<Int>, context: EpisodePlaybackContext,
    catalog: PlaybackServerCatalog, round: RefreshRound, reads: MoviePilotReads?, episodes: [MoviePilotEpisode],
    onPartial: @escaping @MainActor ([ServerEpisodeLookup]) async throws -> Void
  ) async throws -> [ServerEpisodeLookup] {
    guard let panel = round.panel else {
      return try await recoverMissing(
        in: native, ids: ids, context: context, catalog: catalog, round: round, reads: reads, episodes: episodes,
        onPartial: onPartial)
    }
    var visible = native
    var completed: [ServerEpisodeLookup]?
    if panel.remaining > .zero {
      let result: Result<[ServerEpisodeLookup], Error>? = await PlaybackMetadataLookup.withinTimeout(panel.remaining) {
        do {
          return .success(try await self.recoverMissing(
            in: native, ids: ids, context: context, catalog: catalog, round: round, reads: reads, episodes: episodes,
            onVerified: { completed = $0 }
          ) { update in
            try self.scope.check()
            visible = update
            // 强刷期间只发布各服原生和剧集组都已核对完的结果。
            if !round.forced || completed != nil { try await onPartial(update) }
          })
        } catch { return .failure(error) }
      }
      if let result { return try result.get() }
    }
    try scope.check()
    if let completed { return completed }
    return visible.map { lookup in
      guard case .loaded(var index) = lookup, index.checkingGroups || index.needsRecovery(for: ids) else { return lookup }
      index.checkingGroups = false
      return .loaded(index.unableToVerifySeason())
    }
  }

  /// 只在原生查询、按季补查和文件偏好核实之后追加。临时结果不写回原生索引。
  private func recoverMissing(
    in original: [ServerEpisodeLookup], ids: Set<Int>, context: EpisodePlaybackContext,
    catalog: PlaybackServerCatalog, round: RefreshRound, reads: MoviePilotReads? = nil,
    episodes: [MoviePilotEpisode] = [], onVerified: ([ServerEpisodeLookup]) -> Void = { _ in },
    onPartial: @MainActor ([ServerEpisodeLookup]) async throws -> Void = { _ in }
  ) async throws -> [ServerEpisodeLookup] {
    var lookups = original
    var pending: [Int] = []
    var checking = false
    for position in original.indices {
      guard case .loaded(var index) = original[position], index.needsRecovery(for: ids) else { continue }
      pending.append(position)
      previousRecovery(for: index, series: context.tmdbID)?.apply(to: &index)
      if !canReuseGroupLists(index, context: context, round: round) {
        checking = true
        index.checkingGroups = true
      }
      lookups[position] = .loaded(index)
    }
    guard !pending.isEmpty else { return original }
    if checking { try await onPartial(lookups) }
    let reads = reads ?? MoviePilotReads(scope: scope, context: context, forced: round.forced)
    var directories: [Int: EpisodeGroupRecovery] = [:]
    for position in pending {
      guard case .loaded(let native) = lookups[position] else { continue }
      let missing = ids.subtracting(native.episodeIDs)
      let result = try await recover(native, context: context, round: round, reads: reads, seeking: missing,
        directoryReady: { directories[position] = $0 }) { partial in
        guard native.checkingGroups, !missing.isDisjoint(with: partial.uncertain.keys) else { return }
        var update = lookups
        update[position] = .loaded(partial)
        try await onPartial(update)
      }
      let added = missing.intersection(result.episodeIDs)
      lookups[position] = try await applyingMemory(
        to: [.loaded(result)], for: added, context: context, targets: catalog.playable, panel: round.panel)[0]
    }
    // 所有服务器都按原有规则选完后才补缺。慢请求或读不到资料时保留完整的原结果。
    var missing = ids
    for case .loaded(let index) in lookups { missing.subtract(index.episodeIDs) }
    guard !missing.isEmpty, !directories.isEmpty, !episodes.isEmpty else { return lookups }
    let targets = episodes.filter { $0.tmdbEpisodeID.map(missing.contains) == true }
    guard context.episodeGroup != nil || targets.contains(where: { $0.seasonNumber > 1 }) else { return lookups }
    onVerified(lookups)
    if missing.count < ids.count { try await onPartial(lookups) }
    // 缺集由全服原生和剧集组结果一次确定。各服共用时限，按原位置回填，不按响应先后选片。
    let panel = round.panel
    try await withThrowingTaskGroup(of: (Int, ServerEpisodeIndex).self) { group in
      for position in pending {
        guard let directory = directories[position], case .loaded(let index) = lookups[position] else { continue }
        group.addTask { [missing] in
          let extra = try await self.supplementAbsolute(
            index, directory: directory, reads: reads, ids: missing, episodes: targets, context: context,
            panel: panel, remembering: true)
          return (position, extra)
        }
      }
      for try await (position, extra) in group {
        try scope.check()
        guard !missing.isDisjoint(with: extra.episodeIDs) else { continue }
        lookups[position] = .loaded(extra)
        if panel != nil {
          onVerified(lookups)
          if !group.isEmpty { try await onPartial(lookups) }
        }
      }
    }
    return lookups
  }

  /// 总集号只提供线索。文件详情核实后才改变缺集、试看和队列判断。
  private func supplementAbsolute(
    _ index: ServerEpisodeIndex, directory: EpisodeGroupRecovery, reads: MoviePilotReads,
    ids: Set<Int>, episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, panel: PlaybackPanelRead?,
    remembering: Bool = false
  ) async throws -> ServerEpisodeIndex {
    guard !ids.isEmpty, index.needsRecovery(for: ids),
      let server = serverPool.currentServer(named: index.serverName) else { return index }
    let limit = min(panel?.remaining ?? PlaybackMetadataLookup.timeout, reads.absoluteTimeRemaining)
    guard limit > .zero else { return index }
    let positions = context.episodeGroup == nil ? episodes.filter { $0.tmdbEpisodeID.map(ids.contains) == true } : []
    @MainActor @Sendable
    func verifiedIndex() async throws -> ServerEpisodeIndex {
      let proposal = try await directory.addingAbsoluteEpisodes(
        to: index, reads: reads.absoluteLookup(), seeking: ids, targets: positions)
      let added = ids.intersection(proposal.episodeIDs).subtracting(index.episodeIDs)
      guard !added.isEmpty else { return index }
      let files = added.sorted().flatMap { proposal.candidates(for: $0, series: context.tmdbID, on: server) }
      return try await self.serverPool.withConnection(to: server, panel: panel) { connection in
        let checks = try await EpisodeMatchLoader.readBatch(Array(files.indices)) { offset in
          _ = try await self.verifiedFile(files[offset], in: proposal, on: connection)
        }
        try self.scope.check()
        try self.serverPool.checkDestination(server.destination)
        var verified: [Int: [ServerEpisodeIndex.UncertainFile]] = [:]
        for (offset, candidate) in files.enumerated() {
          if case .failure(let error)? = checks[offset] { try PlaybackServerPool.rethrowIfInterrupted(error) }
          guard case .success? = checks[offset], let match = candidate.match,
            proposal.recoveryEvidence[candidate.item.id]?.verified == true else { continue }
          verified[candidate.episode, default: []].append(.init(item: candidate.item, match: match))
        }
        var result = index
        for (id, choices) in verified {
          result.addRecovered(choices, for: id, evidence: proposal.recoveryEvidence)
        }
        guard remembering else { return result }
        return try await self.applyingMemory(to: result, for: Set(verified.keys), context: context, on: connection)
      }
    }
    let result: Result<ServerEpisodeIndex, Error>? = await PlaybackMetadataLookup.withinTimeout(limit) {
      do { return .success(try await verifiedIndex()) }
      catch { return .failure(error) }
    }
    try scope.check()
    do { return try result?.get() ?? index }
    catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      return index
    }
  }

  /// 指定的文件或队列目标先查本服，其他季的遗漏不阻塞已经命中的集。
  private func recoverIfNeeded(
    _ native: ServerEpisodeIndex, for ids: Set<Int>, context: EpisodePlaybackContext, round: RefreshRound?,
    reads: MoviePilotReads? = nil, targets: [MoviePilotEpisode]
  ) async throws -> ServerEpisodeIndex {
    guard native.needsRecovery(for: ids) else { return native }
    let reads = reads ?? MoviePilotReads(scope: scope, context: context, forced: round?.forced == true)
    var directory: EpisodeGroupRecovery?
    let result = try await recover(native, context: context, round: round, reads: reads, seeking: ids,
      directoryReady: { directory = $0 })
    guard !targets.isEmpty, let directory else { return result }
    return try await supplementAbsolute(result, directory: directory, reads: reads,
      ids: ids.subtracting(result.episodeIDs), episodes: targets, context: context, panel: round?.panel)
  }

  private func previousRecovery(for index: ServerEpisodeIndex, series: Int) -> EpisodeGroupRecovery.Previous? {
    guard let destination = serverPool.currentServer(named: index.serverName)?.destination else { return nil }
    return previousRecoveries.first { $0.series == series && $0.destination == destination }
  }

  private func canReuseGroupLists(
    _ index: ServerEpisodeIndex, context: EpisodePlaybackContext, round: RefreshRound?
  ) -> Bool {
    guard round?.forced != true, let api = scope.apiService else { return false }
    return api.groupListCacheStatus(
      tmdbID: context.tmdbID, seasons: Set(index.unplacedFiles.compactMap(\.seasonNumber))).loaded
  }

  /// 只用整理记录给候选排序。查询随会话结束，当前轮不等结果，后续轮次可复用。
  private func startGroupHints(_ context: EpisodePlaybackContext, round: RefreshRound?) {
    let forced = round?.forced == true
    let work = context.transferKey
    guard !context.transferNames.isEmpty, let api = scope.apiService,
      api.canReadTransferHistory || api.adminSessionProxy?.availability == .checking,
      forced || (groupHintUpdates[work] == nil && groupHints.cachedValue(for: transferKey(context)) == nil)
    else { return }
    let names = context.transferNames
    let queries = names.map { $0 + "*" } + names.map(Self.containingQuery(for:))
    groupHintUpdates[work]?.cancel()
    groupHintUpdates[work] = Task { [weak self, groupHints, scope] in
      defer { if !Task.isCancelled { self?.groupHintUpdates[work] = nil } }
      guard await api.prepareTransferHistory(), !Task.isCancelled, scope.canContinue,
        let key = self?.transferKey(context) else { return }
      let valid = { @MainActor [weak self] in
        self?.scope.apiService?.canReadTransferHistory == true && self?.transferKey(context) == key
      }
      let prior = self?.transferRecords.cachedValue(for: key)
      let shared = (!forced || prior?.budget === round?.budget) ? prior?.verified : nil
      _ = try? await groupHints.value(
        for: key, forceRefresh: forced, validate: scope.check, shouldStore: valid
      ) {
        guard valid() else { throw CancellationError() }
        let reusable = queries.filter { shared?.queries[$0]?.complete == true }
        let missing = queries.filter { !reusable.contains($0) }
        let batch = try await scope.transferRecords(
          queries: missing, tmdbID: context.tmdbID, previous: [:], pageSize: Self.transferRecordPageSize,
          budget: round?.hintBudget ?? .init(Self.transferRecordPageLimit), valid: valid)
        let rows = reusable.flatMap { shared?.queries[$0]?.records ?? [] } + batch.records
        return EpisodeGroupRecovery.Hints(records: rows, complete: batch.searchedAll(missing))
      }
    }
  }

  private func recover(
    _ native: ServerEpisodeIndex, context: EpisodePlaybackContext, round: RefreshRound?, reads: MoviePilotReads?,
    seeking ids: Set<Int>, directoryReady: (EpisodeGroupRecovery) -> Void = { _ in },
    onPartial: @MainActor (ServerEpisodeIndex) async throws -> Void = { _ in }
  ) async throws -> ServerEpisodeIndex {
    var index = native
    previousRecovery(for: index, series: context.tmdbID)?.apply(to: &index)
    let native = index
    let request = EpisodeGroupRecovery.Scope(native, seeking: ids)
    let seasons = request.seasons
    guard !seasons.isEmpty else { return native }
    let forced = round?.forced == true
    let reads = reads ?? MoviePilotReads(scope: scope, context: context, forced: forced)
    let manual = round?.manualGroup
    let destination = serverPool.currentServer(named: native.serverName)?.destination
    let groups: [EpisodeGroup]
    do {
      groups = try await reads.episodeGroups()
    } catch {
      try scope.check()
      return EpisodeGroupRecovery.unavailable(seasons).applying(to: native, hints: .init())
    }
    guard groups.contains(where: { $0.episode_count > 0 }) else {
      let unverified = Set(native.unplacedFiles.compactMap { file in
        native.previousRecoveryIDs[file.id] == nil ? nil : file.seasonNumber
      })
      let directory = EpisodeGroupRecovery.unavailable(unverified)
      if manual == nil { directoryReady(directory) }
      return directory.applying(to: native, hints: .init())
    }
    // 直连已按路径查过整理记录，不再发起中转专用的无路径线索查询。
    let needsHints = manual == nil && native.unplacedFiles.contains { $0.path?.nilIfBlank == nil }
    func currentHints() -> EpisodeGroupRecovery.Hints? {
      guard needsHints, scope.apiService?.canReadTransferHistory == true else { return nil }
      return groupHints.cachedValue(for: transferKey(context))
    }
    if needsHints, reads.claimHistory(for: context.transferKey) {
      startGroupHints(context, round: round)
    }
    func priority() -> Set<String> {
      var groups = Set([context.episodeGroup].compactMap { $0 })
      if let hints = currentHints() {
        groups.formUnion(hints.groups)
      }
      return groups
    }
    let directory: EpisodeGroupRecovery
    do {
      // 用户确认一份文件时只需核实这组中的位置，不等待仍在查询的其他组。
      let selected = manual.map { id in groups.filter { $0.id == id } } ?? groups
      directory = try await EpisodeGroupRecovery.read(request, groups: selected, preferred: priority, reads: reads) { part in
        var preview = part.applying(to: native, hints: .init())
        preview.checkingGroups = true
        try await onPartial(preview)
      }
    } catch {
      try scope.check()
      directory = .unavailable(seasons)
    }
    let hints = currentHints()
    try scope.check()
    var evidence: [Int: EpisodeGroupRecovery.Evidence] = [:]
    for season in seasons {
      guard var proof = reads.evidence(for: season, native: native.nativeEvidence[season], manualGroup: manual) else { continue }
      proof.excludedGroups = proof.fallbackGroups
      evidence[season] = proof
    }
    if manual == nil { directoryReady(directory) }
    let result = directory.applying(
      to: native, hints: hints ?? .init(), manual: manual != nil,
      unverified: seasons.filter { evidence[$0]?.verified != true },
      superseded: seasons.filter { evidence[$0]?.superseded == true }, evidence: evidence)
    let verified = request.verifiedCopies(excluding: result.recoveryFailures)
    if manual == nil, !verified.isEmpty, let destination,
      serverPool.currentServer(named: native.serverName, destination: destination) != nil {
      var known = previousRecovery(for: native, series: context.tmdbID)
        ?? .init(destination: destination, series: context.tmdbID)
      known.update(from: result, verified: verified)
      previousRecoveries.removeAll { $0.series == context.tmdbID && $0.destination == destination }
      if !known.isEmpty { previousRecoveries.append(known) }
      if previousRecoveries.count > Self.indexCapacity { previousRecoveries.removeFirst() }
    }
    if native.checkingGroups {
      let resolved = result.recoveryEvidence.values.filter { $0.dates.alternatives != nil }.count
      Logger.info("[Playback] 核对其他分季顺序：\(seasons.count) 季，找回 \(result.episodeIDs.subtracting(native.episodeIDs).count) 个候选位置，按日期区分 \(resolved) 个文件，未核实 \(result.recoveryFailures.count) 季")
    }
    return result
  }

  private func transferKey(_ context: EpisodePlaybackContext) -> String {
    let api = scope.apiService
    let partition = api?.accountData.transferPartition ?? (api?.accessPolicy.canViewHistory == true ? "pending" : "unavailable")
    return context.transferKey + "|" + partition
  }

  /// 各入口共用本轮默认分季和分集表，找回时沿用索引记录的缺位依据。
  private func episodeSources(
    _ context: EpisodePlaybackContext, series: SeriesRead, on connection: any MediaServerConnection, refresh: RefreshRound?,
    reads: MoviePilotReads, target: MoviePilotEpisode? = nil
  ) -> EpisodeMatchingSources {
    let key = transferKey(context)
    let profile = Self.profileKey(connection)
    let canRead = scope.apiService?.canReadTransferHistory == true
    // 共享 MP 查询结果，但其他服务器单独发起的查询不能改变本服已编号文件的覆盖范围。
    let cached: SeriesTransferRecords? = canRead ? transferRecords.cachedValue(for: key).flatMap { result in
      guard !result.fromDisk, result.snapshot.valid(at: now()),
        result.files.contains(where: { $0.server == profile && $0.needsRecord }) else { return nil }
      return result
    } : nil
    let combined = cached?.verified?.records.filter { ($0.placement?.episodes.count ?? 0) > 1 } ?? []
    let knownPaths = Set(combined.compactMap { EpisodeFilePath(path: $0.path)?.fullPath })
    // 记忆只提示复查本人的清单中哪个合并文件，不能凭记忆恢复覆盖范围。
    let rememberedPairs = canRead ? fileMemory?.records(for: context.tmdbID).filter {
      $0.server == connection.serverName && $0.coverage != nil
    } ?? [] : []
    // 普通浏览不会为已编号的文件发请求。按集强刷未命中的目标时，才核对可能覆盖它的同季文件。
    let missing = target.flatMap { episode -> MoviePilotEpisode? in
      guard context.episodeGroup == nil, let id = episode.tmdbEpisodeID,
        !series.episodes.contains(where: { $0.hasFile && $0.tmdbEpisodeID == id }) else { return nil }
      return episode
    }
    var checkingPaths = Set<String>()
    let targets = Set(series.episodes.compactMap { file -> TransferRecordQuery.Target? in
      guard file.hasFile, let path = file.path, let parsed = EpisodeFilePath(path: path) else { return nil }
      if file.tmdbEpisodeID != nil, file.episodeNumberEnd == nil,
        rememberedPairs.contains(where: { $0.item == file.id && $0.copy == file.seriesID }) {
        checkingPaths.insert(path)
      } else if refresh?.forced == true, file.tmdbEpisodeID != nil, file.episodeNumberEnd == nil {
        if knownPaths.contains(parsed.fullPath) {
          checkingPaths.insert(path)
        } else if let missing, file.seasonNumber == missing.seasonNumber,
          let first = file.episodeNumber, let number = missing.episodeNumber, first < number {
          checkingPaths.insert(path)
        }
      }
      let coverageKey = file.tmdbEpisodeID.flatMap { firstID -> String? in
        guard file.episodeNumberEnd == nil else { return nil }
        return LibraryRecognitionHistory.digest([
          profile, file.id, parsed.fullPath, String(firstID), file.seasonNumber.map(String.init) ?? "",
          file.episodeNumber.map(String.init) ?? "",
        ])
      }
      return .init(server: profile, itemID: file.id, path: path,
        needsRecord: file.tmdbEpisodeID == nil || checkingPaths.contains(path),
        season: file.seasonNumber, episode: file.episodeNumber, coverageKey: coverageKey)
    })
    rememberTransferRecordRequest(
      key, server: connection.serverName, files: targets, complete: series.incompleteReason == nil)
    var sources = EpisodeMatchingSources(
      seasonList: { try await reads.seasonList($0) },
      seasons: { try await reads.seasons(episodeGroup: $0).compactMap(\.season_number) },
      permitsNumberPlayback: !connection.capabilities.contains(.reliableEpisodeIdentity),
      transferRecords: { [weak self] _ in
        guard let self else { throw CancellationError() }
        guard let api = self.scope.apiService, await api.prepareTransferHistory() else { return EpisodeTransferEvidence() }
        try self.scope.check()
        return try await self.seriesTransferRecords(context, files: targets, round: refresh)
      },
      evidence: { [weak self] episodes, local in
        await self?.episodeEvidence(episodes: episodes, local: local, tmdbID: context.tmdbID, on: connection)
          ?? EpisodeEvidence()
      })
    if !combined.isEmpty, let cached { sources.knownCombinedHistory = cached.evidence(for: targets) }
    sources.checkingPaths = checkingPaths
    return sources
  }

  // MARK: 单集对应的补查

  private static func profileKey(_ connection: any MediaServerConnection) -> String {
    [connection.serverName, connection.reportingIdentity.server.absoluteString, connection.userID].joined(separator: "|")
  }

  /// 读过的媒体库配置和它还新不新（过了 `PlaybackServerPool.connectionTTL` 要重读）；没读过时为 nil。过期的照常用到重读成功为止，
  /// 不然每次重读期间，靠编号确认过的集会短暂变回不确定。
  private func storedLibraryProfiles(for connection: any MediaServerConnection) -> (
    profiles: [MediaLibraryProfile], isFresh: Bool
  )? {
    guard let entry = libraryProfiles[Self.profileKey(connection)] else { return nil }
    return (entry.profiles, now().timeIntervalSince(entry.readAt) < PlaybackServerPool.connectionTTL)
  }

  /// 建对应表时文件以外的依据：只用本机已有的（读过的媒体库配置、TMDB 补查缓存），不等任何外部请求，已确定的集和起播不受影响。
  /// 缺媒体库配置或缓存没查全时在后台开一轮补查（见 `startLookupRound`）。这一轮进行中时，还没确定是哪一集的带编号文件
  /// 记为 `unresolved`，没找到的集先显示正在核对、不能试看；一轮结束后按查到的结果显示（没查成的按可能已有处理）。
  private func episodeEvidence(
    episodes: [ServerMediaItem], local: ServerEpisodeIndex, tmdbID: Int, on connection: any MediaServerConnection
  ) async -> EpisodeEvidence {
    // 按连接身份分：服务器改了地址、换了用户或两台同名时，不沿用另一个连接的核对状态。
    guard Self.libraryManager(connection) != nil, scope.apiService?.canRequestSuperUserEndpoints == true
      || connection.delegatedAuthorization?.permitsNewPlayback == true
    else { return EpisodeEvidence() }
    let roundKey = "\(Self.profileKey(connection))|\(tmdbID)"
    var evidence = EpisodeEvidence()
    var needsRound = false
    var candidates: [ExternalEvidenceRequest.Candidate] = []
    if let stored = storedLibraryProfiles(for: connection) {
      evidence.independentFiles = MediaLibraryProfile.independentFiles(episodes, in: stored.profiles)
      if let request = ExternalEvidenceRequest(
        tmdbID: tmdbID, episodes: episodes, local: local, independentFiles: evidence.independentFiles)
      {
        let cached = await TmdbEpisodeEvidence.collect(
          request, access: nil, locale: tmdbLocale, directory: tmdbDirectory)
        evidence.lookups = cached.lookups
        evidence.translatedSeasons = cached.translatedSeasons
        needsRound = !cached.isComplete
        candidates = request.candidates
      }
      needsRound = needsRound || !stored.isFresh
    } else if let pending = ExternalEvidenceRequest(
      tmdbID: tmdbID, episodes: episodes, local: local, independentFiles: nil)
    {
      // 还没读到媒体库配置（这一轮里先读；或读失败了）：带编号的文件都没法核对，没找到的集不能直接说没有。
      needsRound = true
      candidates = pending.candidates
      for candidate in candidates { evidence.lookups[candidate.itemID] = .unresolved }
      evidence.librarySettingsUnknown = true
    }
    if needsRound {
      startLookupRound(
        roundKey, tmdbID: tmdbID, episodes: episodes, local: local, files: Set(candidates.map(\.lookupKey)),
        on: connection)
    }
    // 只算还没有答案的：缓存里已经有答案（包括有歧义）的新文件不用等。没有答案就是没查全，一定会补查：
    // 不是正在这一轮里查，就是等这一轮结束后马上查（出现新文件、条目换了编号时不等重查间隔），不会一直挂着。
    let checked = checkedLookupFiles[roundKey] ?? []
    evidence.checkingFiles = Set(
      candidates.filter { !checked.contains($0.lookupKey) && evidence.lookups[$0.itemID] == .unresolved }.map(\.itemID))
    return evidence
  }

  /// 进行中的一轮补查：查询任务和到点计时器。哪个先结束都由 `finishLookupRound` 收尾，按 `id` 只收一次。
  /// `files` 是这一轮要查的文件，结束时记为核对过。
  private struct LookupRound {
    let id: UUID
    let files: Set<String>
    let work: Task<Void, Never>
    let timer: Task<Void, Never>

    func cancel() {
      work.cancel()
      timer.cancel()
    }
  }

  /// 后台补查一轮：读媒体库配置、读 MoviePilot 的 TMDB 配置、去 TMDB 查，从开始算最多 `lookupRoundBudget`，
  /// 到点结束。结束时（查没查到、查成没查成都一样）作废集索引、通知详情页重读，“正在核对”不会挂着不走。
  /// 同一部剧在同一台服务器上同时只有一轮；上一轮开始后 `lookupRoundRetryInterval` 内不再开，除非出现了上一轮没查过的文件
  /// （比如刚入库的一集）。`files` 是这次要查的文件。
  private func startLookupRound(
    _ key: String, tmdbID: Int, episodes: [ServerMediaItem], local: ServerEpisodeIndex, files: Set<String>,
    on connection: any MediaServerConnection
  ) {
    guard scope.canContinue, lookupRounds[key] == nil else { return }
    let previous = lastLookupRound[key]
    if let previous, now().timeIntervalSince(previous.startedAt) < Self.lookupRoundRetryInterval,
      files.isSubset(of: previous.files)
    {
      return
    }
    lastLookupRound[key] = (now(), files.union(previous?.files ?? []))
    lateLookupNotices[key]?.cancel()
    lateLookupNotices[key] = nil
    lookupRetries[key]?.cancel()
    lookupRetries[key] = nil
    let deadline = ContinuousClock.now.advanced(by: lookupRoundBudget)
    let id = UUID()
    let work = Task { [weak self] in
      let complete =
        await self?.runLookupRound(tmdbID: tmdbID, episodes: episodes, local: local, on: connection, deadline: deadline)
        ?? true
      self?.finishLookupRound(key, id: id, tmdbID: tmdbID, complete: complete)
    }
    // 到点直接收尾，不等查询退场：排队等名额、等在途请求都不响应取消，等它们会让“正在核对”拖过截止时间。
    // 到点后还没发出的请求在 `TmdbLookupStore` 里按截止时间放弃。
    let timer = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      guard !Task.isCancelled else { return }
      self?.finishLookupRound(key, id: id, tmdbID: tmdbID, complete: false, byDeadline: true)
    }
    lookupRounds[key] = LookupRound(id: id, files: files, work: work, timer: timer)
  }

  /// 一轮补查结束（查完或到点）：停掉查询和计时器，作废集索引，通知详情页重读。查没查到都通知，“正在核对”不会挂着不走。
  /// 没查全（`complete` 为 false）时，过了重查间隔再通知一次，详情页重读时开下一轮。
  /// 到点结束时，已经发出的请求还会把结果写进缓存（最多再等一个请求超时），那时再通知一次。
  private func finishLookupRound(_ key: String, id: UUID, tmdbID: Int, complete: Bool, byDeadline: Bool = false) {
    guard scope.canContinue, let round = lookupRounds[key], round.id == id else { return }
    lookupRounds[key] = nil
    round.cancel()
    checkedLookupFiles[key, default: []].formUnion(round.files)
    evidenceChanged(tmdbID)
    if !complete {
      let delay = lookupRetryDelay
      lookupRetries[key] = Task { [weak self] in
        try? await Task.sleep(for: delay)
        guard let self, self.scope.canContinue else { return }
        self.lookupRetries[key] = nil
        self.evidenceChanged(tmdbID)
      }
    }
    guard byDeadline else { return }
    lateLookupNotices[key] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(URLSessionTmdbTransport.resourceTimeout + 1))
      guard let self, self.scope.canContinue else { return }
      self.lateLookupNotices[key] = nil
      self.evidenceChanged(tmdbID)
    }
  }

  /// 这部剧的补查结果可能变了：它的集索引按新结果重建（换缓存键，见 `evidenceVersions`），通知详情页重读。
  func evidenceChanged(_ tmdbID: Int) {
    guard scope.isActive else { return }
    evidenceVersions[tmdbID, default: 0] += 1
    evidenceUpdates.send(tmdbID)
  }

  /// 返回这一轮是否查全：没有要查的、或该查的都有了答案为 true；读不到配置、请求失败、限流、同账号刷新令牌取消了请求时为 false。
  /// 会话结束、这一轮被取消时为 true（不再重试）。
  private func runLookupRound(
    tmdbID: Int, episodes: [ServerMediaItem], local: ServerEpisodeIndex, on connection: any MediaServerConnection,
    deadline: ContinuousClock.Instant
  ) async -> Bool {
    let profiles: [MediaLibraryProfile]
    let stored = storedLibraryProfiles(for: connection)
    if let stored, stored.isFresh {
      profiles = stored.profiles
    } else if let library = Self.libraryManager(connection) {
      do {
        profiles = try await library.libraryProfiles()
        guard scope.canContinue else { return true }
        libraryProfiles[Self.profileKey(connection)] = (profiles, now())
      } catch {
        // 会话结束或这一轮被收尾：结果没人要了。作用域还在时的取消（同账号刷新令牌）和读取失败一样处理。
        guard scope.canContinue else { return true }
        // 重读失败时沿用读过的；从没读到过就不核实，算没查全。
        guard let stored else {
          if !(error is CancellationError) {
            Logger.warning(
              "[Playback] 没能读取“\(connection.serverName)”的媒体库配置，不用单集外部编号和标题核实: \(PlaybackError.message(for: error))")
          }
          return false
        }
        profiles = stored.profiles
      }
    } else {
      Logger.info("[Playback] “\(connection.serverName)”不支持读取媒体库配置，不用单集外部编号和标题核实")
      guard let stored else { return false }
      profiles = stored.profiles
    }
    let independent = MediaLibraryProfile.independentFiles(episodes, in: profiles)
    guard
      let request = ExternalEvidenceRequest(tmdbID: tmdbID, episodes: episodes, local: local, independentFiles: independent)
    else { return true }
    let access: TmdbAccess
    do {
      if let proxy = scope.apiService?.adminSessionProxy {
        try connection.validateForReading()
        let result = try await proxy.supplement(request, directory: tmdbDirectory, deadline: deadline)
        try connection.validateForReading()
        tmdbLocale = result.locale
        return result.complete
      }
      guard scope.apiService?.canRequestSuperUserEndpoints == true else { return true }
      access = try await scope.withAPI { try await $0.fetchTmdbAccess() }
      tmdbLocale = access.locale
    } catch {
      guard scope.canContinue else { return true }
      if !(error is CancellationError) {
        let reason = (error as? TmdbDirectError)?.message ?? PlaybackError.message(for: error)
        Logger.warning("[Playback] 没有去 TMDB 补查单集：\(reason)")
      }
      return false
    }
    return await TmdbEpisodeEvidence.collect(request, access: access, directory: tmdbDirectory, deadline: deadline)
      .isComplete
  }

  /// 强制重读这一轮里各台服务器要的整理记录：第一台强制重读，其余的跟上那次在途的读取，成功失败都和它一样。失败时不替跟上的各台重试：
  /// 同一个 MoviePilot 刚失败时，这一轮的各台服务器沿用相同结果，让单集匹配继续使用其他依据。
  /// 那次已经读完才来要的：成功了用它写进缓存的结果，失败了（或第一台中途取消）自己再读。都不用这一轮以前的缓存。
  /// 不在强制重读时按缓存读。`files` 记录连接、条目 ID 和当时的路径。
  private func seriesTransferRecords(
    _ context: EpisodePlaybackContext, files: Set<TransferRecordQuery.Target>, round: RefreshRound?
  ) async throws -> EpisodeTransferEvidence {
    guard let round, round.forced else {
      return try await seriesTransferRecords(
        context, files: files, budget: round?.budget ?? .init(Self.transferRecordPageLimit),
        forceRefresh: false, allowsPreview: round?.allowsPreview == true)
    }
    guard round.claimsTransferRecordRefresh() else {
      return try await seriesTransferRecords(
        context, files: files, budget: round.budget, forceRefresh: false, incremental: false,
        acceptsCachedValue: { _ in round.transferRecordsRefreshed })
    }
    // 读到就记成功，在结果写进缓存之前：等这里接着往下跑时，别的服务器可能已经来要了，那时缓存里的已经是这一轮的。
    return try await seriesTransferRecords(
      context, files: files, budget: round.budget, forceRefresh: true, onRead: { round.transferRecordRefreshSucceeded() })
  }

  @MainActor
  private final class SeriesTransferRecords {
    let snapshot: TransferRecordFiles.Snapshot
    var files: Set<TransferRecordQuery.Target>
    let prefixes: Set<String>
    let budget: TransferRecordQuery.Budget
    /// 只有本轮核对过的记录能确认文件，nil 表示尚在等待后台核对。
    let verified: TransferRecordQuery.Batch?
    let shouldPersist: Bool
    var batch: TransferRecordQuery.Batch { snapshot.batch }
    var fromDisk: Bool { verified == nil }

    nonisolated deinit {}

    init(
      _ snapshot: TransferRecordFiles.Snapshot, files: Set<TransferRecordQuery.Target>, prefixes: Set<String>,
      budget: TransferRecordQuery.Budget, verified: TransferRecordQuery.Batch?, shouldPersist: Bool = false
    ) {
      self.snapshot = snapshot
      self.files = files
      self.prefixes = prefixes
      self.budget = budget
      self.verified = verified
      self.shouldPersist = shouldPersist
    }

    func evidence(for targets: Set<TransferRecordQuery.Target>) -> EpisodeTransferEvidence {
      var checked = verified ?? .init(failed: true)
      if fromDisk { checked.preserveConflicts(from: batch) }
      var result = EpisodeTransferEvidence(batch: checked, prefixes: prefixes)
      result.isPreview = fromDisk
      // 已核实记录提供正向证据。快照只参与路径消歧和单集预览。
      guard !targets.isEmpty, fromDisk || (!batch.complete && checked.records != batch.records) else { return result }
      let paths = targets.compactMap(\.filePath)
      let matches = EpisodeFilePath.matches(batch.records, paths: paths, unresolvedPaths: batch.unresolvedPaths ?? [])
      if !fromDisk {
        // 旧记录只能否决本服被更强路径或同级冲突推翻的后缀匹配，不能据此恢复起播资格。
        let current = EpisodeFilePath.matches(checked.records, paths: paths, unresolvedPaths: result.unresolvedPaths)
        for path in paths {
          guard let match = path.match(in: current), match.rank != .exact, let placement = match.placement,
            let combined = matches[path.fullPath], combined.rank >= match.rank, combined.placement != placement
          else { continue }
          result.unresolvedPaths.insert(path.fullPath)
        }
      }
      result.cachedSingles = targets.compactMap { file in
        guard file.needsRecord, let path = file.filePath,
          let placement = path.match(in: matches)?.placement, placement.episodes.count == 1 else { return nil }
        return placement
      }
      return result
    }

    func covers(_ requested: Set<TransferRecordQuery.Target>, queries: [String], in round: TransferRecordQuery.Budget) -> Bool {
      if requested.isSubset(of: files) { return true }
      // 某服的精确命中可以提前结束前缀查询，但不能替后到的另一服确认弱匹配。
      let searchedAll = verified?.searchedAll(queries) == true
      if budget === round, searchedAll { return true }
      // 后到的服务器可以复用同一批记录。同服条目或路径改变时始终重新查询。
      let known = Set(files.map(\.server))
      return requested.subtracting(files).allSatisfy { !known.contains($0.server) }
        && snapshot.covers(requested, requiringExactPath: !searchedAll)
    }
  }

  private struct TransferRecordHistory {
    var last: SeriesTransferRecords?
    var byServer: [String: Set<TransferRecordQuery.Target>] = [:]
    // 同服已编号的文件仍参与路径消歧，整台服务器无需查询时不影响其他服务器的缓存。
    var requestedFiles: Set<TransferRecordQuery.Target> {
      Set(byServer.values.lazy.filter { $0.contains(where: \.needsRecord) }.joined())
    }
    var usedAt: Date
  }

  /// 同一部剧跨服务器合并读取，每个关键词独立增量对账。新文件或同 ID 换路径需要重读。
  private func seriesTransferRecords(
    _ context: EpisodePlaybackContext, files: Set<TransferRecordQuery.Target>, budget: TransferRecordQuery.Budget, forceRefresh: Bool,
    incremental: Bool = true, allowsPreview: Bool = false,
    acceptsCachedValue: @escaping (SeriesTransferRecords) -> Bool = { _ in true },
    onRead: @escaping @MainActor () -> Void = {}
  ) async throws -> EpisodeTransferEvidence {
    let names = context.transferNames
    guard !names.isEmpty else { return EpisodeTransferEvidence() }
    let queries = names.map { $0 + "*" } + names.map(Self.containingQuery(for:))
    let tmdbID = context.tmdbID
    let key = transferKey(context)
    let requested = transferRecordHistory[key]?.requestedFiles ?? files
    let prefixes = Set(names.map { $0 + "*" })
    let disk = scope.apiService?.accountData.transferRecords(for: context.transferKey)
    let currentPartition = { @MainActor [weak self] in self?.transferKey(context) == key }
    let validate = scope.check
    let personal = scope.apiService?.accessPolicy.canViewHistory == true
    let load: @MainActor () async throws -> SeriesTransferRecords = { [weak self] in
      guard let self else { throw CancellationError() }
      try validate()
      let last = self.transferRecordHistory[key]?.last
      var prior = last?.snapshot
      if prior == nil {
        prior = await disk?.read(series: tmdbID, now: self.now())
        try validate()
      }
      let readAt = self.now()
      if !currentPartition() || prior?.valid(at: readAt) == false { prior = nil }
      if allowsPreview, last == nil, let prior, prior.reusable(at: readAt), prior.covers(requested) {
        return SeriesTransferRecords(prior, files: requested, prefixes: prefixes, budget: budget, verified: nil)
      }
      let baseline = incremental && !forceRefresh && prior?.batch.complete == true ? prior : nil
      let previous = baseline?.batch.queries ?? [:]
      let previousChecks = baseline?.currentCoverage(at: readAt) ?? [:]
      let checkedCoverage = Set(previousChecks.keys)
      let targets = forceRefresh || !incremental || prior?.batch.hasUnresolvedConflicts == true ? [] : requested
      var fresh: TransferRecordQuery.Batch
      do {
        fresh = try await self.scope.transferRecords(
          queries: queries, tmdbID: tmdbID, previous: previous,
          pageSize: Self.transferRecordPageSize, budget: budget, targets: targets, checkedCoverage: checkedCoverage,
          valid: { personal || currentPartition() })
      } catch {
        try validate()
        // 读取失败只保留同分区内有效的反证，不重发请求，也不能据此恢复旧的正向归属。
        let incomplete: Bool
        switch error {
        case APIError.decodingError, is DecodingError: incomplete = true
        case let failure as APIError: incomplete = failure.canRetryRead
        default: incomplete = false
        }
        guard incomplete, let prior, (incremental && !forceRefresh) || !prior.batch.conflictingPaths.isEmpty else { throw error }
        fresh = .init(failed: true)
      }
      try validate()
      if fresh.complete { onRead() }
      // 同轮其他服务器已读到的多集记录仍然有效。不能把共享预算耗尽当作又一次空查询。
      if fresh.exhausted, fresh.queries.isEmpty, let last, last.budget === budget { return last }
      fresh.preserveConflicts(from: prior?.batch)
      return SeriesTransferRecords(
        .refreshed(fresh, previous: prior, queries: queries, files: requested, previousChecks: previousChecks, at: self.now()),
        files: requested, prefixes: prefixes,
        budget: budget, verified: fresh, shouldPersist: fresh.complete || prior != nil || fresh.hasUnresolvedConflicts)
    }
    return try await scope.run {
      var value: SeriesTransferRecords
      do {
        value = try await transferRecords.value(
          for: key, forceRefresh: forceRefresh,
          acceptsCachedValue: {
            $0.snapshot.reusable(at: now()) && (allowsPreview || !$0.fromDisk)
              && $0.covers(requested, queries: queries, in: budget) && acceptsCachedValue($0)
          }, validate: validate, shouldStore: currentPartition, load: load)
        if currentPartition(), !value.covers(requested, queries: queries, in: budget) {
          // 在途请求发出后才发现的新条目，需要与本次文件一起核实。
          value = try await transferRecords.value(
            for: key, forceRefresh: true, validate: validate, shouldStore: currentPartition, load: load)
        }
      } catch {
        try validate()
        switch error {
        case is CancellationError where !personal && !currentPartition():
          // 管理员退出后仍可按本人媒体库中的编号判断。任务取消或所属会话失效由 validate 抛出。
          return EpisodeTransferEvidence(complete: false)
        case APIError.authenticationChallenge, APIError.confirmedForbidden, APIError.unauthorized,
          APIError.credentialsRejected, APIError.httpStatus(401, _, _), APIError.httpStatus(403, _, _):
          transferRecords.removeCachedValue(forKey: key)
          if transferRecordHistory.removeValue(forKey: key)?.last != nil { evidenceChanged(tmdbID) }
          disk?.remove()
        default: break
        }
        throw error
      }
      try validate()
      // 同一次登录补齐账号归属时仍可使用本人本轮查到的结果。代查变化不能交付旧管理员的记录。
      guard currentPartition() else {
        guard personal, scope.apiService?.accessPolicy.canViewHistory == true,
          let live = value.verified else { return EpisodeTransferEvidence(complete: false) }
        return EpisodeTransferEvidence(batch: live, prefixes: prefixes)
      }
      if value.budget === budget { value.files.formUnion(requested) }
      let last = transferRecordHistory[key]?.last
      if value !== last {
        if value.fromDisk {
          rememberTransferRecords(value, for: key)
          updateTransferRecords(context, key: key, cached: value)
        } else if let fresh = value.verified {
          if !fresh.queries.isEmpty {
            rememberTransferRecords(value, for: key)
            if value.shouldPersist { disk?.store(value.snapshot) }
          } else if last?.fromDisk == true {
            rememberTransferRecords(value, for: key)
          }
          // 即使记录相同，展示状态也要从“正在核对”切到本次查询的结论。
          if last?.fromDisk == true { evidenceChanged(tmdbID) }
        }
      }
      if !allowsPreview, value.fromDisk {
        await transferUpdates[key]?.value
        try validate()
        guard currentPartition(), let updated = transferRecordHistory[key]?.last, !updated.fromDisk else {
          return EpisodeTransferEvidence(complete: false)
        }
        value = updated
      }
      return value.evidence(for: files)
    }
  }

  /// 命中本地记录后的增量读取与正常查询合并。强刷会接管在途读取，后台不能反过来覆盖强刷。
  private func updateTransferRecords(_ context: EpisodePlaybackContext, key: String, cached: SeriesTransferRecords) {
    guard transferUpdates[key] == nil else { return }
    transferUpdates[key] = Task { [weak self] in
      guard let self else { return }
      defer {
        self.transferUpdates[key] = nil
        // 回包无法解码或核对期间分区变化时，也要结束这份卡片预览，通知页面按当前状态重读。
        if self.scope.canContinue, self.transferRecordHistory[key]?.last === cached {
          self.transferRecords.removeCachedValue(forKey: key)
          self.evidenceChanged(context.tmdbID)
        }
      }
      guard self.scope.canContinue, self.transferRecordHistory[key]?.last === cached,
        self.transferKey(context) == key else { return }
      _ = try? await self.seriesTransferRecords(
        context, files: cached.files, budget: .init(Self.transferRecordPageLimit), forceRefresh: false)
    }
  }

  /// 完整读取替换旧清单。部分读取只更新已读到的条目，避免旧挂载路径继续参与排序。
  private func rememberTransferRecordRequest(
    _ key: String, server: String, files: Set<TransferRecordQuery.Target>, complete: Bool
  ) {
    guard scope.canContinue, !files.isEmpty || transferRecordHistory[key] != nil else { return }
    if transferRecordHistory[key] == nil, transferRecordHistory.count >= Self.transferRecordHistoryCapacity,
      let oldest = transferRecordHistory.min(by: { $0.value.usedAt < $1.value.usedAt })?.key
    {
      transferRecordHistory[oldest] = nil
    }
    var history = transferRecordHistory[key] ?? TransferRecordHistory(usedAt: now())
    history.byServer = history.byServer.filter { serverPool.currentServer(named: $0.key) != nil }
    if complete {
      history.byServer[server] = files
    } else {
      let ids = Set(files.map(\.itemID))
      let kept = history.byServer[server]?.filter { !ids.contains($0.itemID) } ?? []
      history.byServer[server] = files.union(kept)
    }
    history.usedAt = now()
    transferRecordHistory[key] = history
  }

  private func rememberTransferRecords(_ records: SeriesTransferRecords, for key: String) {
    guard scope.canContinue else { return }
    transferRecordHistory[key, default: TransferRecordHistory(usedAt: now())].last = records
  }

  /// 退回的包含匹配。剧名里没有 `*`、`?` 时原样传，MoviePilot 分词后做包含匹配；有的话 MoviePilot 会按通配符对整串匹配，
  /// 前后补上 `*` 才是包含。
  private static func containingQuery(for title: String) -> String {
    title.contains("*") || title.contains("?") ? "*\(title)*" : title
  }

  private struct SessionIndex {
    let index: ServerEpisodeIndex
    let policy: PlaybackServerCatalog.ItemIDPolicy
    let connectionID: UUID
  }

  /// 播放中的当前服务器上这部剧的集索引，ID 核对规则按当前的服务器配置。
  private func sessionEpisodeIndex(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, forceRefresh: Bool = false,
    checking target: MoviePilotEpisode? = nil, remembering ids: Set<Int> = [], reads: MoviePilotReads? = nil,
    episodes: [MoviePilotEpisode] = []
  ) async throws -> SessionIndex {
    try await serverPool.withEpisodeConnection(from: connection) { catalog, connection in
      let policy = catalog.itemIDPolicy(on: connection.serverName, for: context)
      let round = RefreshRound(forced: forceRefresh)
      // 刷新文件清单不要求丢弃有效分集表。播完追更时由导航提供本轮的指定季刷新策略。
      let native = try await self.episodeIndex(
        context, on: connection, policy: policy, refresh: round, reads: reads, target: target)
      let requested = target?.tmdbEpisodeID.map { Set([$0]) } ?? ids
      let index = try await self.recoverIfNeeded(native, for: requested, context: context, round: round, reads: reads,
        targets: target.map { [$0] } ?? episodes)
      let checked = try await self.applyingMemory(to: index, for: requested, context: context, on: connection)
      return SessionIndex(index: checked, policy: policy, connectionID: connection.cacheIdentity)
    }
  }

  /// 一台服务器上对得上这部剧的整剧条目：按外部编号找到的（同一部剧可能在几个媒体库里各有一个）都留着，
  /// 再按入库记录里的 ID 补上那一份（见 `PlaybackServerPool.idFallbackStrictness`）。某一步失败时返回读到的那些和失败的原因；
  /// 一份都没找到又有失败时抛出那个错误：无法确认这台上没有。
  private func seriesCopies(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, policy: PlaybackServerCatalog.ItemIDPolicy,
    playback: Bool = false
  ) async throws -> ServerItemSearch {
    let original = context.libraryItem
    func knownCopies() -> Set<String> {
      guard playback else { return [] }
      var known = Set<String>()
      if let copy = context.copy, serverPool.currentServer(named: connection.serverName, destination: copy.destination) != nil {
        known.insert(copy.id)
      }
      for record in fileMemory?.records(for: context.tmdbID) ?? [] where record.server == connection.serverName {
        known.insert(record.copy)
      }
      return known
    }
    var result = try await serverPool.libraryCopies(
      matching: context.expected, on: connection, originalID: original?.itemID,
      strictness: policy.strictness(on: connection.serverName, owner: original?.server, expected: context.expected),
      includeOriginal: true, knownIDs: knownCopies, verifyCopy: { context.verifiesCopy($0) == true })
    if result.hasMore, connection.panelRead != nil {
      result.failures.append(PlaybackError.episodeUnavailable("未能读全整剧副本，请重新读取"))
    }
    if !disputedCopies.isEmpty, let server = serverPool.currentServer(named: connection.serverName) {
      for copy in Set(result.items.map(\.id)) {
        let key = DisputedCopy(destination: server.destination, series: context.tmdbID, copy: copy)
        guard disputedCopies.contains(key) else { continue }
        do {
          let current = try await serverPool.currentItem(copy, on: connection)
          try scope.check()
          try serverPool.checkDestination(server.destination)
          guard let current, current.id == copy, let matches = context.verifiesCopy(current) else {
            throw PlaybackError.episodeUnavailable("无法核实整剧编号，请重新核对媒体库")
          }
          if matches {
            disputedCopies.remove(key)
          } else {
            // 已确定是另一部剧，不影响其他有效副本的完整度和续播。
            result.items.removeAll { $0.id == copy }
          }
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          result.items.removeAll { $0.id == copy }
          result.failures.append(error)
        }
      }
    }
    if result.items.isEmpty, let failure = result.failures.first { throw failure }
    return result
  }

  /// 读一台服务器上这部剧的集：先找出对得上的整剧条目（见 `seriesCopies`），再逐份读集。
  /// 某一步失败（按外部编号查找、按 ID 补查、某一份的集）时用读到的那些，并记下没读全；一份都没读到时抛出错误。
  /// 读到的集交给 `EpisodeMatchLoader` 和 MoviePilot 的集对应（要用的集列表、整理记录由 `sources` 按需读取）。
  private static func loadEpisodeIndex(
    _ series: SeriesRead, on connection: any MediaServerConnection, reads: MoviePilotReads,
    sources: EpisodeMatchingSources, preview: Bool = false
  ) async throws -> ServerEpisodeIndex {
    var series = series
    // 默认表能定位的文件只查已播出的缺集。文件本身就在默认表之外时，保留服务器范围供剧集组核对。
    if !preview, let mp = connection as? MoviePilotServerConnection {
      series.episodes = try await mp.client.combining(series.episodes) { season, followers in
        guard let list = try? await reads.seasonList(.init(episodeGroup: nil, season: season)) else { return false }
        let numbers = Set(list.compactMap(\.episodeNumber))
        if followers.contains(where: { !numbers.contains($0 - 1) && !numbers.contains($0) }) { return true }
        return list.contains { episode in
          episode.episodeNumber.map(followers.contains) == true && EpisodeEntry.notAiredDate(episode.airDate) == nil
        }
      }
    }
    let incomplete = series.incompleteReason
    if !preview, let incomplete {
      Logger.warning("[Playback] “\(connection.serverName)”上这部剧没有读全: \(incomplete)")
    }
    var index = try await EpisodeMatchLoader.index(
      serverName: connection.serverName, hasSeries: !series.copies.isEmpty, episodes: series.episodes,
      incompleteReason: incomplete, listedSeriesIDs: series.listedSeriesIDs, sources: sources, describe: PlaybackError.message(for:))
    for season in Set(index.unplacedFiles.compactMap(\.seasonNumber)) {
      index.nativeEvidence[season] = reads.nativeEvidence(for: season)
    }
    index.copyCoverage = series.coverage
    index.hasPartialListing = incomplete != nil
    index.blocksContinuation = ServerEpisodeRead.blocksKnownFile(series.episodes, gaps: series.gaps)
    index.supplementalSeasons = series.supplementalSeasons
    return index
  }

  /// 一台服务器上这部剧各份副本的集（见 `readSeries`）。
  private struct SeriesRead {
    let copies: [ServerMediaItem]
    let coverage: EpisodeCopyCoverage
    var episodes: [ServerMediaItem]
    /// 找副本、读某一份的集失败时的原因：用读到的那些，并记下没读全。
    let failures: [Error]
    let gaps: [ServerEpisodeRead.Gap]
    let supplementalSeasons: [ServerEpisodeRead.Season]
    let listedSeriesIDs: [String: String]

    // 原生季与当前显示季可能跨季重排，未证实对应关系时缺口作用于所有未匹配的集。
    var incompleteReason: String? { gaps.first?.reason ?? failures.first.map { PlaybackError.message(for: $0) } }
  }

  /// 面板内并行读取同服副本，按原清单顺序合并。中间结果只供展示，完整一轮才交给索引缓存。
  private func readSeries(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, policy: PlaybackServerCatalog.ItemIDPolicy,
    refreshingMaps: Bool = false, partial: ((SeriesRead) async throws -> Void)? = nil
  ) async throws -> SeriesRead {
    let result = try await seriesCopies(context, on: connection, policy: policy, playback: true)
    let copies = result.items
    let progressive = connection.panelRead != nil && copies.count > 1 && partial != nil
    var reads = Array<Result<ServerEpisodeRead, Error>?>(repeating: nil, count: copies.count)
    @MainActor @Sendable
    func read(_ copy: ServerMediaItem) async throws -> Result<ServerEpisodeRead, Error> {
      try self.scope.check()
      if refreshingMaps, let mp = connection as? MoviePilotServerConnection {
        mp.client.invalidateMaps(seriesID: copy.id)
      }
      do {
        return try await self.serverPool.recovering { try await connection.episodes(seriesID: copy.id) }
      } catch let error as MediaServerError where progressive && error.reason == .unreachable {
        // 同服还有请求能成功时，只把超时算在这一份。全部失败仍交给连接池重探。
        return .failure(error)
      }
    }
    if progressive {
      try await withThrowingTaskGroup(of: (Int, Result<ServerEpisodeRead, Error>).self) { group in
        var next = 0
        func enqueue() {
          let position = next
          next += 1
          group.addTask { (position, try await read(copies[position])) }
        }
        while next < min(4, copies.count) { enqueue() }
        for try await (position, value) in group {
          try scope.check()
          reads[position] = value
          if next < copies.count { enqueue() }
          if case .success = value, reads.contains(where: { $0 == nil }) {
            try await partial?(assembleSeries(result, reads: reads, on: connection))
          }
        }
      }
    } else {
      for (position, copy) in copies.enumerated() { reads[position] = try await read(copy) }
    }
    return try assembleSeries(result, reads: reads, on: connection)
  }

  private func assembleSeries(
    _ result: ServerItemSearch, reads: [Result<ServerEpisodeRead, Error>?], on connection: any MediaServerConnection
  ) throws -> SeriesRead {
    let copies = result.items
    var coverage = EpisodeCopyCoverage(searched: result.checkedIDs)
    var episodes: [ServerMediaItem] = []
    var failures: [Error] = []
    var gaps: [ServerEpisodeRead.Gap] = []
    var supplementalSeasons: [ServerEpisodeRead.Season] = []
    var owners: [String: String] = [:]
    var ambiguous = Set<String>()
    var needsListing = false
    for (copy, response) in zip(copies, reads) {
      switch response {
      case nil:
        coverage.failed.insert(copy.id)
      case .success(let read):
        for item in read.items {
          let owner = item.seriesID ?? copy.id
          if let previous = owners.updateValue(owner, forKey: item.id), previous != owner {
            ambiguous.insert(item.id)
          }
          if item.seriesID == nil { needsListing = true }
        }
        episodes += read.items
        if !read.unreadSeasons.isEmpty { coverage.unreadSeasons[copy.id] = read.unreadSeasons }
        gaps += read.gaps
        supplementalSeasons += read.supplementalSeasons
      case .failure(let error):
        coverage.failed.insert(copy.id)
        failures.append(error)
      }
    }
    if let failure = failures.first, failures.count == copies.count { throw failure }
    if reads.contains(where: { $0 == nil }) { failures.append(URLError(.timedOut)) }
    if !ambiguous.isEmpty {
      gaps.append(.init(season: nil, reason: "同一条目属于多个整剧副本，请重新核对媒体库"))
      episodes.removeAll { ambiguous.contains($0.id) }
    }
    return SeriesRead(
      copies: copies, coverage: coverage, episodes: episodes, failures: result.failures + failures,
      gaps: gaps, supplementalSeasons: supplementalSeasons,
      listedSeriesIDs: needsListing && connection is EmbyServerConnection ? owners : [:])
  }

  /// 按集起播：先用缓存的集索引逐台试（入库查询给的所属服务器在前），第一台能播的为准。都不行时，重读缓存里有这部剧、
  /// 却没能播这一集的服务器再试一次：这一集可能刚入库，缓存给的条目可能已经删了或重新刮削成了别的集，也可能上次没读全。
  /// 别的服务器缓存里就能播时，不为所属服务器上刚入库的可能先重读一遍整部剧。服务器报错不自动重试（先试其他副本和服务器）。
  /// 以编号为准：先只试确定的文件，各台都没有确定能播的，才按服务器顺序试只按季号集号对上的。
  /// 每台服务器的读取和起播都在 `PlaybackServerPool.withConnection` 里，缓存的地址连不上时换地址重试。
  func prepareEpisode(
    _ queued: QueuedEpisode, accepting acceptance: EpisodeMatchAcceptance, catalog: PlaybackServerCatalog, findDisc: Bool = false,
    certificateFailures: inout [String: MediaServerError]
  ) async throws -> PlaybackPlan {
    guard let tmdbEpisodeID = queued.episode.tmdbEpisodeID else {
      throw PlaybackError.episodeUnavailable(EpisodeAvailability.UnidentifiableReason.missingEpisodeID.message)
    }
    // 换人后，原观看记录挑出的集也失效。目录重试时先复核，再按外部编号跨服找文件。
    try serverPool.checkDestination(queued.continuationDestination)
    try serverPool.checkDestination(queued.rememberedDestination)
    if let file = queued.chosenFile?.id ?? queued.pick?.file {
      let choice = queued.intent.candidate
      var queued = queued
      queued.context = queued.context.including(choice)
      let server = try catalog.serverForDirectItem(named: file.server, destination: choice?.destination)
      return try await serverPool.withPreparationConnection(to: server, certificateFailures: &certificateFailures) { connection in
        let detail = try await self.refreshPanelDetail(choice, on: connection)
        // 选片、选轨共用有效的面板索引，文件本身仍在起播前实时核对。
        let native = try await self.episodeIndex(
          queued.context, on: connection, policy: catalog.itemIDPolicy(on: server.name, for: queued.context),
          refresh: nil, target: queued.episode, panelFile: choice)
        var manual: RefreshRound?
        if let match = queued.chosenFile?.match, match.recovery != nil, match.requiresManualConfirmation {
          manual = RefreshRound(forced: false)
          manual?.manualGroup = match.episodeGroup
        }
        let raw = try await self.recoverIfNeeded(native, for: [tmdbEpisodeID], context: queued.context, round: manual,
          targets: [queued.episode])
        let index = choice?.remembered == true
          ? try await self.applyingMemory(to: raw, for: [tmdbEpisodeID], context: queued.context, on: connection) : raw
        guard let current = index.candidates(
          for: tmdbEpisodeID, series: queued.context.tmdbID, on: server, presentedInstance: self.serverPool.presentedInstance(for: server)
        ).first(where: { $0.id == file }),
          choice?.stillMatches(current) ?? current.confirmed,
          !current.isManualOnly || queued.isManualOnly,
          choice?.usesCardPermission != true || current.confirmed || current.match?.acceptsCardPlayback == true,
          queued.pick == nil || queued.pick?.file == file
        else { throw PlaybackError.episodeUnavailable("播放文件已变化，请重新选择") }
        if queued.chosenFile != nil, !current.remembered {
          try await self.verifySelectedCopy(current, in: index, context: queued.context, on: connection)
        }
        let fresh = try await self.verifiedFile(
          current, in: index, on: connection, detail: detail, forCard: choice?.usesCardPermission == true)
        var selected = queued
        selected.coverage = index.coverage(of: current.item)
        return try await PlaybackPreparation.prepare(
          fresh, on: connection, read: self.reporter.progressRead,
          preferredSourceID: queued.pick?.versionID(for: file), episode: selected,
          groupEvidence: index.recoveryEvidence[file.itemID], findDisc: findDisc)
      }
    }
    var preferred = queued.preferredFile
    var verified: [String: ServerEpisodeIndex] = [:]
    let progressServer = catalog.playable.first { $0.destination == queued.continuationDestination }
    let available = catalog.playable.first { $0.destination == queued.availableDestination }
    let firstServer = preferred?.server ?? available?.name ?? queued.context.libraryItem?.server
    let saved = fileMemory?.records(for: queued.context.tmdbID).filter { $0.episode == tmdbEpisodeID } ?? []
    let required = Set(saved.map(\.server))
    let source = progressServer.flatMap { server in
      firstServer != server.name || required.contains(where: { $0 != server.name }) ? server.name : nil
    }
    // 进度来源与本集文件同时核对。首选所在服本来就要读，同一台只查一次。
    // 从开始核对起给来源服一个短窗口报告冲突，不让离线的来源服挡住已经确认的下一集。
    let sourceDeadline = ContinuousClock.now.advanced(by: .milliseconds(200))
    let sourceRead: SharedAttempt<ServerEpisodeLookup>?
    if let source, !required.contains(source), let progressServer {
      sourceRead = SharedAttempt { _ in
        let loaded = try await self.episodeLookups(
          queued.context, catalog: catalog, checking: queued.episode, only: [source], recheckingSource: source)
        return loaded.first ?? Self.timedOut(progressServer)
      }
    } else {
      sourceRead = nil
    }
    defer { sourceRead?.task.cancel() }
    if !required.isEmpty {
      let loaded = try await episodeLookups(
        queued.context, catalog: catalog, checking: queued.episode, remembering: [tmdbEpisodeID],
        only: required, recheckingSource: source)
      for case .loaded(let index) in loaded { verified[index.serverName] = index }
      if let choice = EpisodeAvailability.rememberedFile(tmdbEpisodeID, lookups: loaded) {
        preferred = ServerFileRef(server: choice.server, itemID: choice.item.id)
      }
    }
    // 来源已没有可用文件或清单身份冲突时，不沿用旧集号去试其他服务器。
    struct IncompleteProgressSource: Error {}
    func invalidContinuation(on server: PlaybackServer) -> PlaybackError {
      continuationInvalidations.send(.init(series: queued.context.tmdbID, incompleteSources: [server.destination]))
      return .episodeUnavailable("媒体服务器的剧集列表不完整，请重新核对或手动选集")
    }
    func checkSource(waitForConflict: Bool) async throws {
      guard let progressServer else { return }
      if waitForConflict, let sourceRead, sourceRead.completion.result == nil {
        let remaining = ContinuousClock.now.duration(to: sourceDeadline)
        if remaining > .zero {
          _ = await PlaybackMetadataLookup.withinTimeout(remaining) {
            try? await sourceRead.completion.wait()
          }
        }
      }
      try scope.check()
      try serverPool.checkDestination(progressServer.destination)
      // 读取失败只表示这次没有新证据。已经返回的身份冲突或整剧消失才会推翻原集号。
      if verified[progressServer.name] == nil, case .loaded(let index) = try sourceRead?.completion.result?.get() {
        verified[progressServer.name] = index
      }
      if let index = verified[progressServer.name], index.blocksContinuation || !index.hasSeries {
        throw IncompleteProgressSource()
      }
    }
    let candidates = catalog.playable(preferring: preferred?.server ?? firstServer)
    guard !candidates.isEmpty else { throw PlaybackError.noPlayableServer }
    var lookups: [String: ServerEpisodeLookup] = [:]
    var firstError: Error?
    var missingIdentity: PlaybackError?
    var outdated: [PlaybackServer] = []
    var uncertain: [PlaybackServer] = []
    /// 重读过时的服务器是一轮：各台都重读，整理记录只重读一次。
    let refreshRound = RefreshRound()
    let cachedRound = RefreshRound(forced: false)
    /// 这一轮已经重建过集索引的服务器。
    var refreshedServers: Set<String> = []
    /// 先跨服试有可靠依据的副本，再尝试仅有日期差异的副本。编号冲突只能明选。
    enum Pass { case cached, refreshed, credible, uncertain, recovered }
    for pass in [Pass.cached, .refreshed, .credible, .uncertain, .recovered] {
      let servers: [PlaybackServer]
      switch pass {
      case .cached: servers = candidates
      case .refreshed: servers = outdated
      case .recovered:
        // 原生未命中仍须强刷，不能让旧清单中的按组推测遮住刚入库的文件。
        let native = candidates.compactMap { lookups[$0.name] }
        let results = try await recoverMissing(
          in: native, ids: [tmdbEpisodeID], context: queued.context, catalog: catalog, round: cachedRound,
          episodes: [queued.episode])
        var recovered: [PlaybackServer] = []
        for case .loaded(let index) in results {
          guard let server = candidates.first(where: { $0.name == index.serverName }),
            case .loaded(let original) = lookups[server.name], original.needsRecovery(for: [tmdbEpisodeID]) else { continue }
          lookups[server.name] = .loaded(index)
          verified[server.name] = index
          if index.episodeIDs.contains(tmdbEpisodeID) { recovered.append(server) }
        }
        let remembered = EpisodeAvailability.rememberedFile(tmdbEpisodeID, lookups: results)?.server
        servers = recovered.sorted { lhs, rhs in
          func rank(_ server: PlaybackServer) -> Int {
            if server.name == remembered { return .min }
            return verified[server.name]?.uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID).first?.match.credibilityRank ?? .max
          }
          return rank(lhs) < rank(rhs)
        }
      case .credible, .uncertain:
        servers = candidates.filter { server in uncertain.contains { $0.name == server.name } }
      }
      for server in servers {
        do {
          if pass == .cached, server == progressServer, let sourceRead {
            switch try await sourceRead.value() {
            case .loaded(let index): verified[server.name] = index
            case .failed(_, let message): throw PlaybackError.episodeUnavailable(message)
            }
          }
          let (index, attempt) = try await serverPool.withPreparationConnection(
            to: server, certificateFailures: &certificateFailures
          ) {
            connection in
            var reread = false
            while true {
              let refresh = pass == .refreshed || reread
              if refresh { refreshedServers.insert(server.name) }
              let index: ServerEpisodeIndex
              if !refresh, let checked = verified[server.name] {
                index = checked
              } else {
                let rebuilt = try await self.episodeIndex(
                  queued.context, on: connection, policy: catalog.itemIDPolicy(on: server.name, for: queued.context),
                  refresh: refresh ? refreshRound : cachedRound, target: queued.episode)
                index = try await self.applyingMemory(
                  to: rebuilt, for: [tmdbEpisodeID], context: queued.context, on: connection,
                  recovery: refresh ? refreshRound : cachedRound)
                verified[server.name] = index
              }
              if server == progressServer, index.blocksContinuation || (source != nil && !index.hasSeries) {
                throw IncompleteProgressSource()
              }
              let uncertainFiles = index.uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID)
              // 重建后的索引里，这份文件可能已按新编号确定，或者换成了另一档：确定的先试，明确属于别剧的文件始终排除。
              let confirmed = pass == .cached || pass == .refreshed || pass == .recovered || reread
                ? index.confirmedEpisodes(tmdbEpisodeID: tmdbEpisodeID) : []
              // 续播点所在的那份只按季号集号对上、许可又允许播它时，和确定的文件一起先试：不为别的服务器上确定的那份
              // 从头播。实际试的每份都按同一个许可筛（`accepts`），不能自动换到编号指向别剧的文件。
              let preferredUncertain = uncertainFiles.filter {
                $0.item.id == queued.preferredFile?.itemID && queued.preferredFile?.server == connection.serverName
                  && Self.accepts($0.match, acceptance)
              }.map(\.item)
              let files =
                switch pass {
                case .cached, .refreshed: confirmed + preferredUncertain
                case .recovered:
                  confirmed + uncertainFiles.filter { Self.accepts($0.match, acceptance) }.map(\.item)
                case .credible:
                  confirmed + uncertainFiles.filter { Self.accepts($0.match, acceptance) && $0.match.hasNoContraryEvidence }
                    .map(\.item)
                case .uncertain:
                  // 重建过索引（`reread`）时按当前许可重新考虑新索引里的全部候选：可信的那一轮已经过了，
                  // 新找到的没有反证的副本不能漏掉（`uncertainEpisodes` 已按可信程度排好，它在前）。
                  confirmed + uncertainFiles.filter {
                    Self.accepts($0.match, acceptance) && (reread || !$0.match.hasNoContraryEvidence)
                  }.map(\.item)
                }
              // 要先试的那份文件（续播点在它上面）这一集的索引里没有：索引可能是它入库前建的，先重建这台的索引再试，
              // 不然会从头播另一份。这一轮已经重建过的不再重读。
              if let preferred = queued.preferredFile, preferred.server == connection.serverName, !refresh,
                !refreshedServers.contains(server.name),
                !files.contains(where: { $0.id == preferred.itemID }),
                !uncertainFiles.contains(where: { $0.item.id == preferred.itemID })
              {
                reread = true
                continue
              }
              if !files.isEmpty, server != progressServer {
                try await checkSource(waitForConflict: true)
              }
              let attempt = try await self.prepareFirstPlayable(
                Self.preferringFile(index.rememberedOrder[tmdbEpisodeID] == nil ? queued.preferredFile : nil,
                                    in: files, on: connection.serverName), on: connection,
                episode: queued, tmdbEpisodeID: tmdbEpisodeID, index: index, forCard: acceptance == .confirmedOnly, findDisc: findDisc)
              // 按季号集号对上的文件起播前核对不过（重新刮削换了外部编号、季号集号或路径）：按新证据重建这台的索引，
              // 用同样的许可再试一次。这一轮已经重建过的不再重读。
              guard attempt.prepared == nil, attempt.foundStale, pass == .credible || pass == .uncertain,
                !refreshedServers.contains(server.name)
              else { return (index, attempt) }
              reread = true
            }
          }
          if let prepared = attempt.prepared {
            if server != progressServer { try await checkSource(waitForConflict: false) }
            return prepared
          }
          lookups[server.name] = .loaded(index)
          if firstError == nil { firstError = attempt.error }
          if missingIdentity == nil { missingIdentity = attempt.missingIdentity }
          guard pass == .cached || pass == .refreshed else { continue }
          let matches = index.uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID)
          let canTry = matches.contains { Self.accepts($0.match, acceptance) }
          if canTry, !uncertain.contains(server) { uncertain.append(server) }
          let isMissing = index.confirmedEpisodes(tmdbEpisodeID: tmdbEpisodeID).isEmpty && matches.isEmpty
          if pass == .cached, index.hasSeries, isMissing || attempt.foundStale || index.incompleteReason != nil {
            outdated.append(server)
          }
        } catch is IncompleteProgressSource {
          throw invalidContinuation(on: progressServer ?? server)
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          // 本轮重建失败后，后续尝试不能再选刷新前的同一份文件。
          if refreshedServers.contains(server.name) {
            uncertain.removeAll { $0.name == server.name }
            verified[server.name] = nil
          }
          if firstError == nil { firstError = error }
          lookups[server.name] = .failed(server: server.name, message: PlaybackError.message(for: error))
        }
      }
    }
    if let firstError { throw firstError }
    let availability = EpisodeAvailability.resolve(
      queued.episode, lookups: candidates.compactMap { lookups[$0.name] })
    if availability == .notOnServer, case .server(let destination) = queued.context.origin {
      try serverPool.checkDestination(destination)
    }
    switch availability {
    case .failed(let reason):
      throw PlaybackError.episodeUnavailable(reason)
    case .uncertain(let server, let match) where match.requiresManualConfirmation:
      throw PlaybackError.episodeUnavailable(match.queueConflictMessage(server: server))
    case .playable, .uncertain:
      // 集索引里有，重新读取时条目已经变了。
      throw missingIdentity ?? PlaybackError.episodeUnavailable(EpisodeAvailability.notOnServerMessage)
    default:
      throw missingIdentity
        ?? PlaybackError.episodeUnavailable(availability.message ?? EpisodeAvailability.notOnServerMessage)
    }
  }

  /// 在一台服务器上起播一集的结果。
  struct EpisodeAttempt {
    var prepared: PlaybackPlan?
    /// 第一份读取失败的原因（服务器报错、拒绝播放等，已写明服务器和那一步）
    var failure: Error?
    /// 都不能直连时，第一份的原因
    var unsupported: PlaybackError?
    /// 集索引里有匹配，重新读取条目却拿不到它的单集编号。
    var missingIdentity: PlaybackError?
    /// 重新读取条目时未能确认索引里的匹配，需要刷新集索引。
    var foundStale = false
    /// 只知道条目 ID、条目上又没有编号，要按集索引核对。
    var detailForIndex: ServerMediaItem?

    /// 都没播成时报给用户的原因：读取失败在前（稍后重试可能就好），不能直连在后；都没有时为 nil。
    var error: Error? { failure ?? unsupported }
  }

  private enum EpisodeCandidate {
    case prepared(PlaybackPlan)
    case stale(PlaybackError?)
    case missingEpisodeID
    case needsIndex(ServerMediaItem)
  }

  /// 通用起播许可不覆盖编号冲突。只有用户在面板明确选择的文件才能播放。
  static func accepts(_ match: UncertainEpisodeMatch, _ acceptance: EpisodeMatchAcceptance) -> Bool {
    guard !match.requiresManualConfirmation else { return false }
    return match.acceptsCardPlayback || acceptance >= .consistentNumberMatches
  }

  /// 把要先试的文件（`QueuedEpisode.preferredFile`）排到最前，其余保持原顺序。不在这台服务器上、不在 `files` 里时原样返回。
  static func preferringFile(_ preferred: ServerFileRef?, in files: [ServerMediaItem], on server: String)
    -> [ServerMediaItem]
  {
    guard let preferred, preferred.server == server, let index = files.firstIndex(where: { $0.id == preferred.itemID })
    else { return files }
    var ordered = files
    ordered.insert(ordered.remove(at: index), at: 0)
    return ordered
  }

  /// 同一集在一台服务器上的各个条目（不同媒体库各一个）逐个试：先重新读条目，续播点以服务器此刻为准；
  /// 重新核对还是集索引里记的那一集后才准备播放（见 `ServerEpisodeIndex.recheck`）。无法确认、读取失败或不能直连时，继续试其他副本。
  /// 未提供索引时候选只是条目 ID（播放中换集），条目上没有编号时留给调用方按集索引核对。
  private func prepareFirstPlayable(
    _ candidates: [ServerMediaItem], on connection: any MediaServerConnection, episode: QueuedEpisode,
    tmdbEpisodeID: Int, index: ServerEpisodeIndex? = nil, forCard: Bool = false, findDisc: Bool = false
  ) async throws -> EpisodeAttempt {
    var attempt = EpisodeAttempt()
    for candidate in candidates {
      let result = try await serverPool.recovering { () -> EpisodeCandidate in
        guard let detail = try await connection.item(id: candidate.id, timeout: nil), detail.kind == .episode
        else { return .stale(nil) }
        try scope.check()
        let judgement = index?.judgement(of: candidate, as: tmdbEpisodeID, forCard: forCard)
          ?? EpisodeFileJudgement(file: nil, tmdbEpisodeID: tmdbEpisodeID)
        let fresh = connection.playbackDetail(detail, matching: judgement.file)
        if candidate.isEpisodeSummary, candidate.tmdbEpisodeID == nil, fresh.tmdbEpisodeID != nil,
          ServerEpisodeIndex.matchesSummary(candidate, fresh) {
          evidenceChanged(episode.context.tmdbID)
        }
        switch ServerEpisodeIndex.admit(fresh, as: judgement) {
        case .same:
          var selected = episode
          selected.coverage = judgement.coverage
          return .prepared(try await PlaybackPreparation.prepare(
            fresh.admitted(as: judgement), on: connection, read: reporter.progressRead,
            episode: selected, groupEvidence: judgement.recovery, findDisc: findDisc))
        case .changed: return .stale(nil)
        case .recoveryDateConflict: return .stale(Self.recoveryDateChanged)
        case .lostEpisodeID: return .missingEpisodeID
        case .needsIndex: return .needsIndex(detail)
        }
      }
      switch result {
      case .success(.prepared(let prepared)):
        attempt.prepared = prepared
        return attempt
      case .success(.stale(let reason)):
        attempt.foundStale = true
        attempt.missingIdentity = attempt.missingIdentity ?? reason
      case .success(.needsIndex(let detail)):
        attempt.detailForIndex = detail
      case .success(.missingEpisodeID):
        attempt.foundStale = true
        attempt.missingIdentity = .episodeUnavailable(
          "无法确认这一集：媒体服务器“\(connection.serverName)”重新读取的剧集条目缺少 TMDB 编号，可刷新元数据后重试")
      case .failure(let error):
        if case .unsupported(let reason)? = error as? PlaybackError {
          if attempt.unsupported == nil { attempt.unsupported = .unsupported(reason) }
        } else if attempt.failure == nil {
          attempt.failure = error
        }
      }
    }
    return attempt
  }

  /// 重新读取时已确认队列条目消失或指向另一集，且同集的其他副本也无法接替。
  struct StaleQueueItem: LocalizedError {
    let reason: PlaybackError
    var errorDescription: String? { reason.errorDescription }
  }

  /// 播放中换到另一集：先试要求的条目；它已经不在、对不上、没有编号要按集索引核对、读取失败或不能直连时，
  /// 才读集索引，试同一集在这台服务器上的其他条目（要求的条目过时了就重读集索引）。
  /// 都没播成时：有读取失败或不能直连就报它；否则按集索引说明（没读全时说是哪一步失败，见 `ServerEpisodeIndex.availability`）。
  func prepareSwitchedEpisode(
    _ itemID: String, _ queued: QueuedEpisode, on connection: any MediaServerConnection,
    gap: QueuedEpisode.GapFallback? = nil
  ) async throws -> PlaybackPlan {
    try scope.check()
    guard let tmdbEpisodeID = queued.episode.tmdbEpisodeID else {
      throw PlaybackError.episodeUnavailable(EpisodeAvailability.UnidentifiableReason.missingEpisodeID.message)
    }
    let requested = try await self.prepareFirstPlayable(
      [ServerMediaItem(id: itemID, kind: .episode)], on: connection, episode: queued, tmdbEpisodeID: tmdbEpisodeID)
    if let prepared = requested.prepared { return prepared }
    // 无编号和合并文件要按当前索引核实。手动切集时，旧依据只用于判断文件失效，
    // 临时读不到补查结果不能作为跳到另一集的依据。
    var supplemental: EpisodeFileJudgement?
    var stale = requested.foundStale
    var unconfirmedDate = false
    if case .adjacent(_, let judgement) = gap, let file = judgement.file, let detail = requested.detailForIndex {
      supplemental = judgement
      let fresh = connection.playbackDetail(detail, matching: file)
      let date = judgement.recoveryDates.conflict(with: fresh)
      stale = !ServerEpisodeIndex.matchesDirectFile(file, fresh, matchedEpisode: false)
      if let owner = judgement.listedSeriesID, let current = fresh.seriesID, owner != current { stale = true }
      if case .differs? = date { stale = true }
      unconfirmedDate = !stale && date == .unknown
    }
    var refreshed = stale
    var index: ServerEpisodeIndex
    var alternate: EpisodeAttempt
    repeat {
      do {
        index = try await sessionEpisodeIndex(queued.context, on: connection, forceRefresh: refreshed, checking: queued.episode).index
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        throw requested.error ?? error
      }
      let alternates = index.playableEpisodes(tmdbEpisodeID: tmdbEpisodeID, forQueue: true).filter {
        requested.detailForIndex != nil || $0.id != itemID || $0.tmdbEpisodeID != tmdbEpisodeID
      }
      alternate = try await self.prepareFirstPlayable(
        alternates, on: connection, episode: queued, tmdbEpisodeID: tmdbEpisodeID,
        index: index)
      if let prepared = alternate.prepared { return prepared }
      if supplemental?.recovery?.superseded == true { stale = true }
      guard !refreshed, alternate.foundStale || (supplemental != nil && alternates.isEmpty) else { break }
      refreshed = true
    } while true
    if let error = requested.failure ?? alternate.failure ?? requested.unsupported ?? alternate.unsupported {
      throw error
    }
    let availability = index.availability(of: tmdbEpisodeID)
    if case .failed(let reason) = availability { throw PlaybackError.episodeUnavailable(reason) }
    if let missingIdentity = requested.missingIdentity ?? alternate.missingIdentity { throw missingIdentity }
    if unconfirmedDate { throw PlaybackError.episodeUnavailable("暂时无法根据播出日期确认这一集，请稍后重试") }
    let reason: PlaybackError
    switch availability {
    case .uncertain(let server, let match) where match.requiresManualConfirmation:
      throw PlaybackError.episodeUnavailable(match.queueConflictMessage(server: server))
    case .playable, .uncertain, .notOnServer:
      reason = .episodeUnavailable("媒体服务器“\(connection.serverName)”上已经找不到这一集")
    case .checking(let server, _):
      // 播放器里不会自动更新，请用户稍后再试。
      throw PlaybackError.episodeUnavailable(EpisodeAvailability.checkingQueueMessage(server: server))
    case let other:
      reason = .episodeUnavailable(other.message ?? EpisodeAvailability.notOnServerMessage)
    }
    if stale { throw StaleQueueItem(reason: reason) }
    throw reason
  }

  // MARK: - 播放队列（上一集、下一集）

  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, from playback: PreparedPlayback, refresh: Bool = false,
    includeAbsolute: Bool = true
  ) async throws -> EpisodeNavigator.Outcome {
    try scope.check()
    guard let queued = playback.episode else { return .end }
    // 只强刷当前季。索引和导航必须用同一份分集表，跳过多个缺集也沿用这一轮。
    let reads = MoviePilotReads(scope: scope, context: queued.context, forced: false,
      refreshingSeason: refresh ? queued.episode.seasonNumber : nil)
    var refreshedIndex: SessionIndex?
    var refreshedSeason: [MoviePilotEpisode]?
    if refresh {
      async let index = refreshedEpisodeIndex(queued.context, on: playback.connection, reads: reads)
      async let season = refreshedSeasonEpisodes(queued.context, season: queued.episode.seasonNumber, reads: reads)
      (refreshedIndex, refreshedSeason) = await (index, season)
      try scope.check()
    }
    var navigation = queued
    var episodeIDsOnServer: Set<Int>?
    // 首页和按首集 ID 直接换集时，整理记录里的结束集不在详情中。只采用与正在播的文件一致的索引。
    let checkHistory = direction == .next && queued.discProgram == nil && queued.coverage.ids.isEmpty && playback.item.path != nil
    if direction == .previous || checkHistory {
      let index =
        if let refreshedIndex { refreshedIndex } else {
          try? await sessionEpisodeIndex(queued.context, on: playback.connection, reads: reads)
        }
      if direction == .previous {
        if let index, index.index.unplacedFiles.isEmpty { episodeIDsOnServer = index.index.episodeIDs }
      } else if let index = index?.index, let id = queued.episode.tmdbEpisodeID,
        let file = index.confirmedEpisodes(tmdbEpisodeID: id).first(where: { $0.id == playback.item.id }) {
        let judgement = index.judgement(of: file, as: id)
        if !judgement.coverage.ids.isEmpty, ServerEpisodeIndex.admit(playback.item, as: judgement) == .same {
          navigation.coverage = judgement.coverage
        }
      }
    }
    try scope.check()
    return try await EpisodeNavigator.adjacent(
      direction, from: navigation, currentItemID: playback.item.id, episodeIDsOnServer: episodeIDsOnServer,
      loadSeason: { [weak self] season in
        guard let self else { throw CancellationError() }
        try self.scope.check()
        if season == queued.episode.seasonNumber, let refreshedSeason { return refreshedSeason }
        return try await self.seasonEpisodes(queued.context, season: season, reads: reads)
      },
      status: { [weak self] episode in
        guard let self else { throw CancellationError() }
        return try await self.queueStatus(
          episode, context: queued.context, current: playback.connection, currentIndex: refreshedIndex,
          reads: reads, includeAbsolute: includeAbsolute)
      })
  }

  /// 播完时重读当前服务器上这部剧的集；失败记日志、返回 nil，照常用缓存。
  private func refreshedEpisodeIndex(
    _ context: EpisodePlaybackContext, on connection: any MediaServerConnection, reads: MoviePilotReads
  ) async -> SessionIndex? {
    do {
      return try await sessionEpisodeIndex(context, on: connection, forceRefresh: true, reads: reads)
    } catch {
      if !(error is CancellationError) {
        Logger.warning("[Playback] 重新读取当前服务器上的剧集失败: \(PlaybackError.message(for: error))")
      }
      return nil
    }
  }

  /// 播完时重读当前季的 MoviePilot 集列表；失败记日志、返回 nil，照常用缓存。
  private func refreshedSeasonEpisodes(_ context: EpisodePlaybackContext, season: Int, reads: MoviePilotReads) async -> [MoviePilotEpisode]? {
    do {
      return try await seasonEpisodes(context, season: season, reads: reads)
    } catch {
      if !(error is CancellationError) {
        Logger.warning("[Playback] 重新读取第 \(season) 季集列表失败: \(PlaybackError.message(for: error))")
      }
      return nil
    }
  }

  /// 队列面板只列当前服务器上能播的集，不必连其他服务器；读不到当前服务器的集时报错。
  /// 正在播的那一季读不到、或读到的列表里没有这一集时，用这一集所在的那份（见 `EpisodeNavigator.currentSeasonList`）。
  func playableEpisodes(inSeason season: Int, from playback: PreparedPlayback) async throws -> [EpisodeQueueEntry] {
    try scope.check()
    guard let queued = playback.episode else { return [] }
    let isCurrentSeason = season == queued.episode.seasonNumber
    let list: [MoviePilotEpisode]
    do {
      let loaded = try await seasonEpisodes(queued.context, season: season)
      list = isCurrentSeason ? EpisodeNavigator.currentSeasonList(queued, loaded: loaded) ?? loaded : loaded
    } catch let error where isCurrentSeason && !(error is CancellationError) {
      guard let known = EpisodeNavigator.currentSeasonList(queued, loaded: nil) else { throw error }
      list = known
    }
    let current = ServerEpisodeLookup.loaded(try await sessionEpisodeIndex(
      queued.context, on: playback.connection, remembering: Set(list.compactMap(\.tmdbEpisodeID)), episodes: list).index)
    return try await EpisodeNavigator.playableEntries(in: list, discProgram: queued.discProgram) { episode in
      EpisodeQueueStatus.onCurrentServer(episode, lookup: current) ?? .absent
    }
  }

  /// 一季的 MoviePilot 集列表。读到非空列表就记下；读到空列表或读取失败时，有这次会话里读到过的那份（可信的旧列表）就用它。
  /// 没有旧列表时空列表照常返回、读取失败照常抛出，由调用方说明（见 `EpisodeNavigator.adjacent`）。
  private func seasonEpisodes(
    _ context: EpisodePlaybackContext, season: Int, reads: MoviePilotReads? = nil
  ) async throws -> [MoviePilotEpisode] {
    let series = "\(context.tmdbID)|\(context.episodeGroup ?? "")"
    let known = knownSeasons?.series == series ? knownSeasons?.lists[season] : nil
    let list: [MoviePilotEpisode]
    do {
      let source = reads ?? MoviePilotReads(scope: scope, context: context, forced: false)
      let raw = try await source.seasonList(.init(episodeGroup: context.episodeGroup, season: season))
      list = MoviePilotEpisode.list(raw, season: season)
    } catch let error where !(error is CancellationError) {
      guard let known else { throw error }
      Logger.warning("[Playback] 第 \(season) 季集列表读取失败，用之前读到的: \(PlaybackError.message(for: error))")
      return known
    }
    guard !list.isEmpty else {
      if known != nil { Logger.warning("[Playback] MoviePilot 返回的第 \(season) 季集列表是空的，用之前读到的") }
      return known ?? []
    }
    if knownSeasons?.series != series { knownSeasons = KnownSeasons(series: series) }
    knownSeasons?.lists[season] = list
    return list
  }

  /// 一集相对当前服务器的状态。先只看当前服务器：能播、或当前服务器就无法确认时，不必连其他服务器
  /// （见 `EpisodeQueueStatus.onCurrentServer`）；当前服务器上没有时，再看其他服务器以区分“在别处”和“确认没有”。
  /// `currentIndex` 是刚重读到的当前服务器的集索引（播完时），没有时读缓存。
  private func queueStatus(
    _ episode: MoviePilotEpisode, context: EpisodePlaybackContext, current: any MediaServerConnection,
    currentIndex: SessionIndex?, reads: MoviePilotReads, includeAbsolute: Bool
  ) async throws -> EpisodeQueueStatus {
    try await serverPool.withEpisodeConnection(from: current) { catalog, current in
      var currentLookup: ServerEpisodeLookup
      let policy = catalog.itemIDPolicy(on: current.serverName, for: context)
      if let currentIndex, currentIndex.policy == policy, currentIndex.connectionID == current.cacheIdentity {
        currentLookup = .loaded(try await self.supplement(
          currentIndex.index, for: episode, context: context, on: current, forceRefresh: false))
      } else {
        do {
          currentLookup = .loaded(
            try await self.episodeIndex(
              context, on: current, policy: policy, refresh: RefreshRound(forced: false), reads: reads,
              target: episode))
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          currentLookup = .failed(server: current.serverName, message: PlaybackError.message(for: error))
        }
      }
      var directory: EpisodeGroupRecovery?
      if case .loaded(let index) = currentLookup, let id = episode.tmdbEpisodeID {
        let matched = index.needsRecovery(for: [id])
          ? try await self.recover(index, context: context, round: nil, reads: reads, seeking: [id],
            directoryReady: { directory = $0 }) : index
        currentLookup = .loaded(try await self.applyingMemory(to: matched, for: [id], context: context, on: current))
      }
      if let status = EpisodeQueueStatus.onCurrentServer(episode, lookup: currentLookup) { return status }
      try self.scope.check()
      var others = try await self.episodeLookups(context, catalog: catalog, excluding: current.serverName, reads: reads, checking: episode)
      if let id = episode.tmdbEpisodeID, EpisodeAvailability.serverFile(episode, lookups: others) == nil {
        others = try await self.recoverMissing(
          in: others, ids: [id], context: context, catalog: catalog, round: RefreshRound(forced: false), reads: reads)
      }
      let original = EpisodeQueueStatus.resolve(episode, current: currentLookup, others: others)
      switch original {
      case .absent, .unmatched:
        if includeAbsolute, let directory, let id = episode.tmdbEpisodeID, case .loaded(let index) = currentLookup {
          let extra = try await self.supplementAbsolute(index, directory: directory, reads: reads,
            ids: [id], episodes: [episode], context: context, panel: nil, remembering: true)
          if let file = extra.playableEpisode(tmdbEpisodeID: id) {
            return .supplemental(file, extra.judgement(of: file, as: id))
          }
        }
      default: break
      }
      return original
    }
  }
}

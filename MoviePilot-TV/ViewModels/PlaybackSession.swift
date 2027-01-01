import Combine
import Foundation

/// 首次播放、换集和换版本分别计时。重建管线不会重置本次起播的首帧。
struct PlaybackStartup {
  let requested: ContinuousClock.Instant
  var prepared: ContinuousClock.Instant = .now
  /// 「继续观看」入口的预热情况；其他入口（详情页、换集）为 nil，日志不加这一段。
  var prewarm: PlaybackPrewarmState? = nil

  func summary(loaded: ContinuousClock.Instant, firstFrame: ContinuousClock.Instant) -> String {
    func milliseconds(_ time: ContinuousClock.Instant) -> Int64 {
      let elapsed = requested.duration(to: time).components
      return elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    }
    let prewarmText = prewarm.map { "，\($0.rawValue)" } ?? ""
    return "[Playback] 起播耗时 准备完成 \(milliseconds(prepared)) ms，载入返回 \(milliseconds(loaded)) ms，首帧 \(milliseconds(firstFrame)) ms"
      + prewarmText
  }
}

/// 一次全屏播放：持有播放器（`AetherPlayer`），负责起播位置、进度上报和收尾。播放中换集、换版本只替换条目，界面不重新弹出。
/// `stop()` 可重复调用。
@MainActor
final class PlaybackSession: Identifiable {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 播放中定时上报进度的间隔（秒）。3 秒是用户确认的取值，和下面的跳转观察期一起从 10 秒缩短。
  static let progressInterval: Double = 3
  /// 跳转后要连续播满多少秒才采用新位置（秒）。3 秒是用户确认的取值：片尾预览 3 秒以上再退出会记为看完。
  private static let minimumPlaybackAfterSeek: Double = 3

  private enum ViewingState {
    case watching
    case afterSeek(firstPlayingPosition: Double? = nil, latestPosition: Double? = nil)
  }

  let id = UUID()
  /// 在播放界面出现时创建，未展示就不启动解码。
  private(set) var player: AetherPlayer?
  /// 当前条目已经记进日志的 FFmpeg 警告和错误条数（见 `recordEngineLog`）。
  private var loggedEngineMessages = 0
  /// 登记给引擎在系统日志里遮盖的值（见 `PlaybackEngineLog.register`），换条目或停止时注销。
  private var registeredLogSecrets: [String] = []
  private var routes: PlaybackRoutes
  private var routeCredentials: (any PlaybackRouteCredentials)?
  private var currentRoute: PlaybackRoute { routes.current }
  /// 会话确定当前文件还能否恢复，协调器统一决定等待用户的请求、自动恢复或退出。
  struct Failure {
    let message: String
    let recovery: PlaybackSwitch.Recovery?
  }
  var onFailure: ((Failure) -> Void)?
  /// 画面落点用于重开文件，允许写回的观看位置仍由正片进度保护决定。
  struct Interruption {
    let message: String
    let position: Double
    let update: PlaybackReporter.Update?
    let tracks: AetherPlayer.RestartSettings?
  }
  enum InterruptionEvent {
    case interrupted(String)
    case restartFailed(String)
  }
  private(set) var interruption: Interruption?
  var onInterruption: ((InterruptionEvent) -> Void)?
  /// 取流和引擎载入都可以在中断面板中被另一项操作取代。首帧前仍以最后实际看过的文件为准。
  private struct Restart {
    let original: PreparedPlayback
    let requestedTracks: RequestedTracks
    let progress: MainProgressGuard
    let viewing: ViewingState
    let interruption: Interruption
    let sameSource: Bool
  }
  private var restart: Restart?
  var interruptedPlayback: PreparedPlayback { restart?.original ?? prepared }
  /// 换集、换版、切段和中断恢复共用一个在途请求。取代与退出都先取消原请求。
  var switchTask: Task<Void, Never>?
  private var progressNoticeObservation: AnyCancellable?
  private var pendingCredits: PendingCredits?
  /// 对同一目标持续生效的限制只说明一次，恢复保存后再失效时重新提醒。
  private var explainedProgress: (target: PlaybackReportingIdentity, message: String)?
  /// 播放器内的进度、换版和分段读取提示。
  var onNotice: ((String) -> Void)?
  var bindingNotice: ((any MediaServerConnection) -> String?)?
  /// 首帧前自动换上的版本已就绪，播放界面要重新准备并起播。手动换版仍走原来的 completion。
  var onAutomaticItemReplaced: (() -> Void)?
  /// 仅在正片确认播放后记住实际文件。准备、换源和花絮都不触发。
  var onFirstMainPosition: ((_ series: Int?) -> Void)?
  /// 按集播放时，播放界面的队列从这里取上一集、下一集和同季列表。
  weak var episodeQueue: (any EpisodeQueueProviding)?

  private var prepared: PreparedPlayback
  private(set) var partLoad: Task<Void, Never>?
  private(set) var episodeContextLoad: Task<Void, Never>?
  var onEpisodeContextResolved: (() -> Void)?

  /// 已知文件可直接起播。队列和展示信息只交给发起查询的这一集。
  func loadEpisodeContext(includingQueue: Bool, lookupMetadata: Bool = true) {
    episodeContextLoad = Task { [weak self, item, connection, scope] in
      defer {
        if !Task.isCancelled, let self {
          episodeContextLoad = nil
          // 未能补齐整剧编号时，仍可按服务器剧号设置本剧偏好。
          if scope.isActive, !isStopped { onEpisodeContextResolved?() }
        }
      }
      guard scope.canContinue, (try? connection.validateForReading()) != nil else { return }
      if lookupMetadata, let result = await PlaybackMetadataLookup.metadata(
        for: item, media: nil, on: connection, scope: scope, includingQueue: includingQueue) {
        guard let self, scope.canContinue, !isStopped, (try? connection.validateForReading()) != nil else { return }
        prepared.setEpisodeContext(result.episode)
        prepared.moviePilot = result.metadata
        prepared.workTMDBID = result.workTMDBID
        recordMainPlaybackIfReady()
      }
      // 续播和优先季都可以先播原文件，目录读取失败不打断当前集。
      guard includingQueue, let self, scope.canContinue, !isStopped,
        prepared.queueContext == nil || prepared.libraryEpisode?.directory.partial == true,
        let seriesID = item.seriesID?.nilIfBlank, let destination = prepared.playbackDestination,
        let provider = episodeQueue else { return }
      let server = MediaLibraryServer(name: connection.serverName, destination: destination)
      guard let directory = try? await provider.queueDirectory(.init(server: server, id: seriesID), refresh: false),
        scope.canContinue, !isStopped, (try? connection.validateForReading()) != nil else { return }
      let entry = LibraryQueuedEpisode(directory: directory, id: item.id)
      if entry.matchesPlaying(self.item, on: connection) { prepared.queueContext = .library(entry) }
    }
  }

  /// 中转单集在起播后才补整剧编号。正片位置和编号都已核实才交给协调器，先到哪一个都只写一次。
  private func recordMainPlaybackIfReady() {
    guard let record = onFirstMainPosition, mainProgress.confirmed != nil, !isPlayingExtra, !isStopped else { return }
    let series = item.kind == .episode ? (episode?.context.tmdbID ?? prepared.workTMDBID) : nil
    guard item.kind == .movie || series != nil else { return }
    onFirstMainPosition = nil
    record(series)
  }

  private func cancelEpisodeContextLoad() {
    episodeContextLoad?.cancel()
    episodeContextLoad = nil
  }

  /// 补队列属于主集，切段、换版和原位重试只替换流。取流期间已补齐的资料也要交给新流。
  private func carryContext(into next: inout PreparedPlayback) {
    guard next.connection.cacheIdentity == connection.cacheIdentity, next.item.id == item.id else {
      cancelEpisodeContextLoad()
      return
    }
    if let entry = prepared.libraryEpisode {
      next.queueContext = .library(entry)
    } else if next.episode == nil { next.setEpisodeContext(prepared.episode) }
    next.discExpectation = prepared.discExpectation
    if next.linkedDisc == nil { next.linkedDisc = prepared.discForReturn }
    if next.moviePilot == nil {
      next.moviePilot = prepared.moviePilot
      next.workTMDBID = episode?.context.tmdbID ?? prepared.workTMDBID
    }
  }

  /// 本次载入的起播点、确认位置和正片进度保护，见 `MainProgressGuard`。换集、换版时整份换新。
  private var mainProgress: MainProgressGuard

  /// 引擎尚未按正片上下文确认回到主标题前都视为副标题：章节、选轨记忆、上报和自动连播按此隔离。
  var isPlayingSecondaryTitle: Bool { mainProgress.isOnSecondaryTitle(selected: player?.selectedDiscTitleID) }
  /// 画面不是条目的正片（明确标注的花絮版本，或光盘副标题）：不上报、不写选轨和选版记忆、播完不连播。
  var isPlayingExtra: Bool { mainProgress.isAwayFromMain(selected: player?.selectedDiscTitleID) }
  private var viewingState: ViewingState = .watching
  /// 当前条目已交给播放器；换条目后等播放界面再次调用 `start()`。
  private var isItemLoaded = false
  private(set) var isStopped = false
  private var lastReportedPause = false
  private var playerObservation: AnyCancellable?
  /// 账号补核后迁移会补写 `.trackSettings`；正在播放的播放器也要跟上，见 `adoptStoredTextStyle`。
  private var settingsObservation: AnyCancellable?
  private var progressTask: Task<Void, Never>?
  /// 开始、进度、停止和观看进度写回都排进协调器的队列，按顺序发送，见 `PlaybackReporter`。
  private let reporter: PlaybackReporter
  /// 所属播放会话的作用域（随上报队列绑定）：换账号或登出后立刻停止上报、写回和事件处理。
  var scope: PlaybackScope { reporter.scope }
  private let trackStore: TrackMemoryStore
  private let versionStore: PlaybackVersionStore
  private var currentFile: ServerFileRef { ServerFileRef(server: connection.serverName, itemID: item.id) }
  private var startup: PlaybackStartup?
  /// 正片尚未确认的面板预选。切回正片时，已确认的轨道按记忆选择。
  private var requestedTracks: RequestedTracks
  var trackKey: TrackMemoryStore.Key? {
    isPlayingExtra ? nil : mainTrackIdentity?.key
  }

  var skipSeries: TrackMemoryStore.Identity? {
    item.kind == .episode ? mainTrackIdentity : nil
  }

  private var mainTrackIdentity: TrackMemoryStore.Identity? {
    guard !mainProgress.isExtraVersion, !prepared.isTemporary else { return nil }
    return TrackMemoryStore.Identity(
      item: item, server: connection.serverName,
      workTMDBID: episode?.context.tmdbID ?? prepared.workTMDBID)
  }

  init(
    prepared: PreparedPlayback, startPosition: Double, reporter: PlaybackReporter,
    trackStore: TrackMemoryStore, versionStore: PlaybackVersionStore = .disabled, startup: PlaybackStartup
  ) {
    self.trackStore = trackStore
    self.versionStore = prepared.isManualOnly ? .disabled : versionStore
    self.startup = startup
    #if TESTING
      startupPrewarmForTesting = startup.prewarm
    #endif
    self.prepared = prepared.forPlayback()
    requestedTracks = prepared.requestedTracks
    routes = PlaybackRoutes(prepared, history: reporter.scope.strmReachability)
    mainProgress = .firstLoad(prepared, at: startPosition)
    self.reporter = reporter
    settingsObservation = scope.apiService?.accountData.changes(for: [.trackSettings])
      .sink { [weak self] _ in
        MainActor.assumeIsolated { self?.adoptStoredTextStyle() }
      }
  }

  #if TESTING
    /// 本次起播写日志用的预热标记；日志发出后也不清，供测试断言（见 `PlaybackStartup.prewarm`）。
    private(set) var startupPrewarmForTesting: PlaybackPrewarmState?
  #endif

  /// 首选路由的地址；按非地址方式读取时为 nil。可能含密钥，不得写入日志；播放流程读载荷，测试用它核对起播地址。
  var streamURL: URL? { currentRoute.payload.url }
  /// 从哪里取流，只供「媒体信息」显示；换备用路由后跟着变。
  var sourceDescription: String? { currentRoute.sourceDescription }
  var titles: (primary: String, secondary: String?) { prepared.titles }
  /// 以下供播放界面的信息、章节、队列等面板使用。
  var playback: PreparedPlayback { prepared }
  var connection: any MediaServerConnection { prepared.connection }
  var userID: String { prepared.connection.userID }
  var item: ServerMediaItem { prepared.item }
  var episode: QueuedEpisode? { prepared.isManualOnly ? nil : prepared.episode }
  var mediaSource: ServerMediaSource { prepared.stream.source }
  var mediaSources: [ServerMediaSource] { prepared.versionSources }
  var startSeconds: Double { mainProgress.start }
  var canKeepPlaying: Bool { !mainProgress.hasFailed }

  func makePlayer() -> AetherPlayer {
    if let player { return player }
    let player = AetherPlayer()
    self.player = player
    return player
  }

  /// 测试用：在播放界面建立前换成由测试替身驱动的播放器（见 `AetherPlayer.init(signalsForTesting:)`）。
  func usePlayerForTesting(_ player: AetherPlayer) {
    precondition(self.player == nil, "播放器已经建立")
    self.player = player
  }

  /// FFmpeg 的警告和错误写进日志：播放失败时看得出卡在哪一步，比如读不到数据、解不了码。
  /// 解码出错时可能每帧都报，每个条目只记前 `engineLogLimit` 条。流地址和密钥照常隐去。测试也直接调用它模拟引擎。
  /// MKV 里用 zlib 压缩的字幕轨会让 FFmpeg 报 `Unsupported encoding type`（这版 FFmpeg 没编 zlib），但引擎
  /// 自己解压这类字幕包（AetherEngine `EmbeddedSubtitleDecoder`），字幕照常显示；这行只进日志，不作为失败原因。
  func recordEngineLog(_ line: String) {
    guard !isStopped else { return }
    guard loggedEngineMessages < Self.engineLogLimit else { return }
    loggedEngineMessages += 1
    let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
    Logger.warning("[Playback] ffmpeg \(PlaybackEngineLog.redacted(text))")
    if loggedEngineMessages == Self.engineLogLimit {
      Logger.warning("[Playback] FFmpeg 在这个条目上已经记了 \(Self.engineLogLimit) 条警告和错误，后面的不再记")
    }
  }

  static let engineLogLimit = 50

  private var currentSeconds: Double { mainProgress.position }

  /// 跳转后已落定、尚未计入观看进度的位置。暂停时可能没有下一次时钟采样。
  var positionAfterSeek: Double? {
    guard case .afterSeek(_, let latest) = viewingState else { return nil }
    return latest
  }

  private var recoveryPosition: Double {
    if isPlayingSecondaryTitle, let player {
      // 光盘重开时引擎先把时钟清零，副标题第一次确认位置前沿用请求的落点。
      let time = mainProgress.disc?.secondaryPosition ?? player.loadedStartTime ?? player.position
      return time.isFinite ? max(0, time) : 0
    }
    return positionAfterSeek ?? currentSeconds
  }

  /// 首帧前退出时，继续使用起播位置作为观看进度。
  nonisolated static func reportedPosition(confirmed: Double?, startPosition: Double) -> Double {
    let seconds = confirmed ?? startPosition
    return seconds.isFinite ? max(0, seconds) : 0
  }

  /// 起播当前条目：播放界面出现时，以及换条目后各调用一次。
  func start(autoplay: Bool = true, onParts: @escaping ([PlaybackPart]) -> Void = { _ in }) {
    guard !isStopped, !isItemLoaded, interruption == nil, scope.canContinue else { return }
    let player = makePlayer()
    if playerObservation == nil { observe(player) }
    PlaybackEngineLog.attach(self)
    let subtitles = currentRoute.payload.externalSubtitles
    if subtitles.contains(where: { $0.delivery != .engine }) {
      player.subtitleFiles = PlaybackSubtitleFiles(connection: prepared.connection, tracks: subtitles)
    }
    let payload = activateRoute(on: player)
    let secondary = mainProgress.disc?.loadedAsMain == false
    let settings = restart?.sameSource == true ? restart?.interruption : nil
    let startPosition = secondary ? settings?.position ?? 0 : mainProgress.start
    player.load(
      payload, startTime: startPosition > 0 ? startPosition : nil,
      selection: trackSelection(forMainTitle: !secondary), autoplay: autoplay,
      restarting: settings?.tracks)
    guard !isStopped else { return }
    itemDidLoad(isPaused: !autoplay)
    if prepared.needsParts, let first = prepared.firstPart {
      let original = prepared
      let read = reporter.progressRead
      partLoad = Task { [weak self] in
        let resolved = try? await read.includingParts(original.item, on: original.connection, first: first)
        guard let self, !Task.isCancelled else { return }
        self.partLoad = nil
        guard let resolved, self.scope.canContinue else { return }
        self.prepared.item = resolved
        self.publishParts(to: onParts)
      }
    } else {
      publishParts(to: onParts)
    }
  }

  private func registerSecrets(_ payload: PlaybackPayload) {
    let previous = registeredLogSecrets
    registeredLogSecrets = PlaybackEngineLog.register(
      secretsIn: payload, routeKind: currentRoute.kind, redactPath: connection is TrailerConnection)
    PlaybackEngineLog.unregister(previous)
  }

  private func endRoute() {
    routeCredentials?.onChange = nil
    routeCredentials?.stop()
    routeCredentials = nil
    player?.routeCredentials = nil
  }

  private func activateRoute(on player: AetherPlayer) -> PlaybackPayload {
    endRoute()
    let route = currentRoute
    if let diagnostic = routes.diagnostic(omission: prepared.stream.strmOmission) {
      player.diagnosticLog(.info, "[Playback] \(diagnostic)")
    }
    var payload = route.payload
    if mainProgress.disc?.loadedAsMain == false { payload.externalSubtitles = [] }
    if let credentials = route.makeCredentials?() {
      routeCredentials = credentials
      player.routeCredentials = credentials
      credentials.onChange = { [weak self, weak credentials] headers in
        guard let self, self.scope.canContinue, let credentials, self.routeCredentials === credentials, credentials.isActive,
          self.isItemLoaded, !self.isStopped, let player = self.player else { return }
        var updated = self.currentRoute.payload
        updated.headers = self.currentRoute.headers(adding: headers)
        self.registerSecrets(updated)
        player.updateRequestHeaders(updated.headers)
      }
      payload.headers = route.headers(adding: credentials.headers)
    }
    registerSecrets(payload)
    return payload
  }

  /// 只替换地址和头。首帧、上报、待写快照和本次文件的选轨都属于原播放会话。
  private func tryNextRoute(_ failure: PlaybackFailure) -> Bool {
    let previous = currentRoute.kind
    // 中断面板取回的是新清单，重试光盘副标题也一样。盘内切标题本身不重开路由。
    guard isItemLoaded, mainProgress.isStarting, mainProgress.disc == nil || restart != nil,
      let player, player.firstFrameAt == nil,
      routes.advance(after: failure, connectionError: player.initialConnectionError(for: failure)) else { return false }
    let reason = PlaybackFailureMessage.routeFailureReason(failure)
    player.diagnosticLog(.info, "[Playback] 首帧前切换同一版本的线路 \(previous.diagnosticName) → \(currentRoute.kind.diagnosticName)，\(reason)")
    let payload = activateRoute(on: player)
    player.retryRoute(payload)
    return true
  }

  /// 续播前读完列表和首段起播后补读列表共用同一出口。
  private func publishParts(to receive: ([PlaybackPart]) -> Void) {
    receive(item.parts)
    if case .unavailable = item.partList, !isPlayingExtra {
      onNotice?("暂时无法获取分段信息，本次仅播放第一段")
    }
  }

  /// 设置页存当前账号的默认样式，播放器里切换只记这一部片（剧集记整部剧），不改账号默认。
  /// 自动换轨和不支持的样式回退都不改偏好。
  @discardableResult
  func selectTextStyle(_ style: SubtitleTextStyle, trackID: Int) -> Bool {
    guard !isStopped, scope.canContinue, let player,
      player.selectTextStyle(style, trackID: trackID) else { return false }
    // 存储里可能是刚迁移进来的最新值（开播后才核实完成、迁移完成），不能拿开播时的快照整份覆盖。
    // 也要按当前轨的真实能力合并：SRT 上改系统样式不该把这部片「下一条 ASS 用自带样式」的偏好抹掉。
    let supportsEmbedded = player.textStyleMenu?.supportsEmbedded ?? false
    // 花絮版本和光盘副标题不读写记忆，只用账号默认（与 trackKey 同一道门禁）。
    let identity = isPlayingExtra ? nil : mainTrackIdentity
    let defaultStyle = trackStore.settings.subtitleStyle
    var preference = trackStore.memory(for: identity?.key, serverKey: identity?.serverKey)
      .subtitleStyle?.adoptingSystemStyle(from: defaultStyle) ?? defaultStyle
    preference.select(style, supportsEmbedded: supportsEmbedded)
    trackStore.rememberTextStyle(
      preference, for: identity?.key, serverKey: identity?.serverKey)
    // 迁移补上的系统样式播放器还不知道，同步过去，菜单和后续选择都按最新值来。
    player.adoptStoredStyle(preference)
    return true
  }

  /// 账号补核后迁移补写的系统样式要跟上正在播放的播放器；用户明确选过系统样式的不覆盖。
  private func adoptStoredTextStyle() {
    guard !isStopped, let player else { return }
    let adopted = player.subtitleStyle.adoptingSystemStyle(from: trackStore.settings.subtitleStyle)
    player.adoptStoredStyle(adopted)
  }

  /// 这部片（剧集取整部剧）手动选过的画面比例。没选过、花絮版本或认不出作品时为 nil。
  var rememberedVideoScale: VideoScale? {
    guard let identity = mainTrackIdentity else { return nil }
    return trackStore.memory(for: identity.key, serverKey: identity.serverKey).videoScale
  }

  /// 花絮版本和光盘副标题不写记忆，只对这次播放生效。
  func rememberVideoScale(_ scale: VideoScale) {
    guard !isStopped, scope.canContinue, !isPlayingExtra, let identity = mainTrackIdentity else { return }
    trackStore.rememberVideoScale(scale, for: identity.key, serverKey: identity.serverKey)
  }

  var trackSettings: TrackSettings {
    var settings = trackStore.settings
    if connection is TrailerConnection { settings.audio = .automatic }
    return settings
  }

  private func trackSelection(forMainTitle: Bool) -> TrackSelectionPolicy {
    let identity = forMainTitle ? mainTrackIdentity : nil
    return TrackSelectionPolicy(
      source: forMainTitle && prepared.stream.discAttempt?.independent != true ? mediaSource : nil,
      settings: trackSettings,
      memory: trackStore.memory(for: identity?.key, serverKey: identity?.serverKey),
      originalLanguage: prepared.moviePilot?.originalLanguage,
      hasDiscImageRoute: prepared.stream.allRoutes.contains {
        ServerMediaSource.discImageFormat($0.payload.url?.pathExtension) != nil
      },
      requested: forMainTitle ? requestedTracks : .init())
  }

  /// 切光盘标题只重建引擎管线。返回正片时直接从保存的位置打开，避免先从头播放再与自动换轨争抢跳转。
  @discardableResult
  func selectDiscTitle(_ id: Int) -> Bool {
    if let disc = prepared.stream.primary.payload.disc {
      do { _ = try disc.title(id: id) }
      catch { onNotice?(error.localizedDescription); return false }
    }
    guard isItemLoaded, !isStopped, let player, player.isPlaybackReady, !player.isSeeking,
      let current = player.selectedDiscTitleID, current != id, player.discTitles.contains(where: { $0.id == id })
    else { return false }
    if !mainProgress.isAwayFromMainTitle {
      // 先算好再交给 `mainProgress`：它变更期间不能再回头读自己。
      let update = watchUpdate(at: currentSeconds)
      progressNoticeObservation = nil
      mainProgress.leaveMainTitle(current, update: update, tracks: player.reportedTracks)
      saveProgress()
    }
    loadDiscTitle(id, asMain: id == mainProgress.disc?.mainID, on: player)
    return true
  }

  private func loadDiscTitle(_ id: Int, asMain: Bool, on player: AetherPlayer) {
    mainProgress.loadingDiscTitle(asMain: asMain)
    if asMain { viewingState = .watching }
    var payload = currentRoute.payload
    if let routeCredentials { payload.headers = currentRoute.headers(adding: routeCredentials.headers) }
    payload.discTitle = .id(id)
    // Emby 给的外挂、默认流编号和轨道表只对应正片。
    if !asMain { payload.externalSubtitles = [] }
    // 盘内恢复只用本盘离开正片时的位置，不能把上一版本保留的进度当作本盘续播点。
    let resumePosition = currentSeconds
    player.load(
      payload, startTime: asMain && resumePosition > 0 ? resumePosition : nil,
      selection: trackSelection(forMainTitle: asMain))
  }

  /// 请求副标题时若引擎把越界或无效标题夹取回主标题，本次载入没有带正片续播点、外挂字幕和选轨映射；
  /// 按正片上下文重载一次后再回到正片，避免用 0 秒覆盖保留的正片进度。
  @discardableResult
  private func restoreClampedMainTitleIfNeeded() -> Bool {
    guard isItemLoaded, let disc = mainProgress.disc, !disc.loadedAsMain, let player,
      player.settledDiscTitleID == disc.mainID
    else { return false }
    loadDiscTitle(disc.mainID, asMain: true, on: player)
    return true
  }

  /// 起点依赖上次的片长、片源片长缺失、跨段跳转或同源重试时，以本次实测片长核对落点。
  @discardableResult
  private func correctStartOvershootIfNeeded() -> Bool {
    guard !isStopped, isItemLoaded, let player,
      mainProgress.needsMeasuredDuration || prepared.pendingFileDuration != nil
        || (prepared.stream.source.runtimeSeconds ?? 0) <= 0,
      let duration = player.settledDuration,
      mainProgress.startOvershoots(duration: duration)
    else { return false }
    Logger.info("[Playback] 起播位置超出实际片长，从头播放")
    mainProgress.restartFromBeginning()
    viewingState = mainProgress.isPartSeek ? .afterSeek() : .watching
    player.restartFromBeginning()
    return true
  }

  /// 当前条目已交给播放器。独立会话从这里开始，写入观看记录的会话等首次确认位置。
  private func itemDidLoad(isPaused: Bool = false) {
    isItemLoaded = true
    // 接段从头播，确认观看前仍保留目标段的旧位置（包括不足续播门槛的位置）。
    if let index = prepared.currentPartIndex, !item.parts[index].completed {
      mainProgress.holdResumePoint(item.parts[index].position)
    } else {
      mainProgress.holdResumePoint()
    }
    lastReportedPause = isPaused
    if prepared.stream.reporting.reportsWithoutProgress { report(.start, isPaused: isPaused) }
  }

  /// 测试用：不启动播放器，直接进入条目已交给播放器之后的上报流程。
  func itemDidLoadForTesting() { itemDidLoad() }

  var switchOrigin: PlaybackSwitch.Origin {
    let target = interruption?.position ?? mainProgress.position
    let restart: PlaybackPosition = mainProgress.isPartSeek && mainProgress.confirmed == nil
      ? .partSeek(target: target) : .interrupted(at: target)
    return .init(playback: prepared, position: mainProgress.position,
      retained: mainProgress.retainedMainPosition, restartPosition: restart, interruptedAt: target)
  }

  /// 准备成功后才冻结旧文件的进度。取流期间刚出画的版本也能成为回切目标。
  func replaceItem(with next: PreparedPlayback, startup: PlaybackStartup, skippingCredits: Bool = false) {
    guard !isStopped else { return }
    let operation = next.transition.operation
    if isItemLoaded, player?.firstFrameAt != nil { mainProgress.didShowFrame() }
    let ended = endCurrentItem(replacingWith: next, skippingCredits: skippingCredits) ?? interruption?.update
    var next = next
    // 委托直连换密钥后可能重建连接，沿用新连接已核实的目标。只有同一连接能直接继承旧目标。
    if next.playbackDestination == nil {
      next.playbackDestination = next.connection.delegatedAuthorization?.destination
        ?? (next.connection.cacheIdentity == connection.cacheIdentity ? prepared.playbackDestination : nil)
    }
    if case .item = operation {
      // 同一个文件可能覆盖多集，用户选中了另一集时以新的判断为准。
      cancelEpisodeContextLoad()
    } else {
      carryContext(into: &next)
    }
    let measured = isPlayingSecondaryTitle ? nil : player?.settledDuration
    switch operation {
    case .part, .restart(.sameFile):
      if case .part = operation, let ended {
        let target = next.progressKey
        ended.apply(to: &next.item, for: target)
      }
      next.retainPartMetadata(
        from: prepared, measured: measured, embedded: isPlayingSecondaryTitle ? nil : player?.chapters)
    default:
      break
    }
    let progress = mainProgress.replacing(with: next, ended: ended, leaving: prepared, measured: measured)
    if case .restart(let restartMode) = operation, let interruption {
      restart = Restart(
        original: prepared, requestedTracks: requestedTracks, progress: mainProgress, viewing: viewingState,
        interruption: interruption, sameSource: restartMode == .sameFile)
    } else {
      restart = nil
    }
    interruption = nil
    player?.handOverForItemReplacement()
    if restart == nil, let old = prepared.stream.primary.payload.disc, old !== next.stream.primary.payload.disc {
      if case .version = operation { old.closeReaders() } else { old.revoke() }
    }
    loggedEngineMessages = 0
    self.startup = startup
    prepared = next.forPlayback()
    if case .item = operation, prepared.libraryEpisode?.directory.partial == true {
      loadEpisodeContext(includingQueue: true, lookupMetadata: false)
    }
    // 同文件重开时沿用尚未确认的面板选择，已确认的轨道由中断快照恢复。
    if restart?.sameSource != true { requestedTracks = .init() }
    routes = PlaybackRoutes(prepared, history: scope.strmReachability)
    mainProgress = progress
    if restart?.sameSource == true, case .afterSeek = viewingState {
      viewingState = .afterSeek()
    } else {
      viewingState = progress.isPartSeek ? .afterSeek() : .watching
    }
    lastReportedPause = false
  }

  /// Local 取新版本的流时就可能使旧会话失效。若切换失败，重新订阅会收到旧流的最新回执。
  func beginSwitch() {
    cancelSwitch()
    if prepared.resumePolicy == .moviePilotLocal { progressNoticeObservation = nil }
  }

  func resumeProgressNoticesAfterFailedSwitch() {
    guard !isStopped, prepared.resumePolicy == .moviePilotLocal, player?.firstFrameAt != nil else { return }
    observeProgressNotices()
  }

  func cancelSwitch() {
    switchTask?.cancel()
    switchTask = nil
  }

  /// 取流还未返回时只需取消请求。已开始载入时结束新文件的上报并撤销引擎载入，
  /// 下一次选择沿用中断处的段、时钟和轨道，不继承未出画版本裁剪过的起点。
  func cancelRestart() {
    guard interruption != nil || restart != nil else { return }
    cancelSwitch()
    guard let restart else { return }
    endCurrentItem()
    player?.stop(keepsDisplayMode: true)
    var original = restart.original
    if let disc = prepared.stream.primary.payload.disc, disc !== original.stream.primary.payload.disc {
      disc.revoke()
    }
    carryContext(into: &original)
    prepared = original
    requestedTracks = restart.requestedTracks
    routes = PlaybackRoutes(prepared, history: scope.strmReachability)
    mainProgress = restart.progress
    viewingState = restart.viewing
    interruption = restart.interruption
    self.restart = nil
    startup = nil
  }

  func stop() {
    guard !isStopped else { return }
    isStopped = true
    cancelEpisodeContextLoad()
    cancelSwitch()
    endCurrentItem()
    playerObservation = nil
    settingsObservation = nil
    progressTask?.cancel()
    progressTask = nil
    player?.stop()
    prepared.stream.primary.payload.disc?.revoke()
    prepared.linkedDisc?.disc.revoke()
    restart?.original.stream.primary.payload.disc?.revoke()
    PlaybackEngineLog.detach(self)
    PlaybackEngineLog.unregister(registeredLogSecrets)
    registeredLogSecrets = []
    onFailure = nil
    onInterruption = nil
    interruption = nil
    restart = nil
    onNotice = nil
    onAutomaticItemReplaced = nil
    onFirstMainPosition = nil
    onEpisodeContextResolved = nil
  }

  /// 采用播放器已经确认的正片时钟，跳转落点和花絮时钟都不能抢占它。
  private var lastDiscCheckpoint: ContinuousClock.Instant?
  private func saveLocalPosition(periodic: Bool = false) {
    guard let local = prepared.stream.discAttempt?.local, let position = mainProgress.confirmed,
      !mainProgress.isStarting, mainProgress.canWriteProgress(for: prepared.stream.reporting),
      prepared.stream.primary.payload.disc?.revoked != true else { return }
    // 暂停、退出和切后台仍即时落盘，避免跟随服务器心跳反复编码本地历史。
    if periodic, let lastDiscCheckpoint, lastDiscCheckpoint.duration(to: .now) < .seconds(30) { return }
    lastDiscCheckpoint = .now
    let duration = prepared.stream.primary.payload.disc?.durationSeconds
      ?? prepared.durationSeconds(playerSeconds: player?.settledDuration)
    if let mp = prepared.connection as? MoviePilotServerConnection, mp.client.requiresPersonalBinding {
      // 回到前台或绑定到期后的第一笔本机写入也须核实身份。沿用上报队列，让退出和后台保存都能等到它。
      reporter.enqueue(.localPosition, for: reportedItem) { [scope] in
        await DiscWatchProgress.checkBinding(on: mp, scope: scope)
        local.save(position, duration: duration, on: mp, scope: scope)
      }
    } else {
      local.save(position, duration: duration, on: prepared.connection, scope: scope)
    }
  }

  /// 失败版本仍需结束服务器上的播放会话。后台保存和停止共用同一个写回判断。
  private func progressToSave(stopping: Bool = false) -> PlaybackReporter.Update? {
    guard !prepared.isIndependentDisc, mainProgress.canWriteProgress(for: prepared.stream.reporting) else { return nil }
    return watchUpdate(at: currentSeconds, stopping: stopping)
  }

  /// 上报会改写观看记录的流必须已经采用过本文件的正片位置。换版或重试继承的旧记录只供本地交接。
  private func writableProgress(_ update: PlaybackReporter.Update?) -> PlaybackReporter.Update? {
    let stream = prepared.stream
    guard stream.capabilities.contains(.writesProgress), let update else { return nil }
    if case .withProgress = stream.reporting, mainProgress.confirmed == nil || update.progress.itemID != stream.item.id {
      return nil
    }
    return update
  }

  /// 取流、轨道和上报目标都属于离开的文件，切换后不能从当前播放器重新取得。
  @MainActor
  private struct FileReport {
    let connection: any MediaServerConnection
    let stream: PreparedStream
    let item: PlaybackReporter.Item
    let destination: PlaybackServer.Destination?
    let position: Double
    let tracks: PlaybackTrackIndices

    func save(_ update: PlaybackReporter.Update, on reporter: PlaybackReporter) {
      reporter.enqueue(.saveProgress, for: item, destination: destination, update: update, reports: stream.reporting) {
        await connection.saveProgress(stream, progress: update.progress, tracks: tracks)
      }
    }

    func finish(_ update: PlaybackReporter.Update?, on reporter: PlaybackReporter) {
      let ending = PlaybackEnd(
        stream: stream, positionSeconds: position, progress: update?.progress, tracks: tracks,
        canRetry: { [weak reporter, item] in reporter?.canRetryFinish(for: item) == true })
      reporter.enqueue(.finish, for: item, destination: destination, update: update, reports: stream.reporting) { [connection] in
        await connection.finish(ending)
      }
    }
  }

  private var fileReport: FileReport {
    FileReport(connection: connection, stream: prepared.stream, item: reportedItem,
      destination: prepared.playbackDestination, position: currentSeconds,
      tracks: mainProgress.disc?.tracks ?? player?.reportedTracks ?? .init())
  }

  /// 等待的是下一集，而非它的某次取流。同一集重试、换版或恢复读盘都保留上一集的停止上报。
  @MainActor
  private struct PendingCredits {
    let destination: PlaybackReporter.Item
    let file: FileReport
    let actual: PlaybackReporter.Update
    let completed: PlaybackReporter.Update
    let canSend: @MainActor () -> Bool
    var savedForBackground = false

    mutating func saveForBackground(on reporter: PlaybackReporter) {
      guard !savedForBackground, canSend() else { return }
      savedForBackground = true
      file.save(actual, on: reporter)
    }
  }

  private func settleCredits(advanced: Bool) {
    guard let pending = pendingCredits else { return }
    pendingCredits = nil
    guard pending.canSend() else { return }
    pending.file.finish(advanced ? pending.completed : pending.actual, on: reporter)
  }

  @discardableResult
  private func endCurrentItem(
    replacingWith next: PreparedPlayback? = nil, skippingCredits: Bool = false
  ) -> PlaybackReporter.Update? {
    let destination = next.flatMap { playback -> PlaybackReporter.Item? in
      guard playback.item.kind == .episode, !playback.isExtraVersion else { return nil }
      return .file(playback.item.id, on: playback.connection)
    }
    if pendingCredits?.destination != destination { settleCredits(advanced: false) }
    progressNoticeObservation = nil
    endRoute()
    player?.endFileRequests()
    partLoad?.cancel()
    partLoad = nil
    guard isItemLoaded else { return nil }
    isItemLoaded = false
    guard !mainProgress.isExtraVersion else { return nil }
    saveLocalPosition()
    let update = progressToSave(stopping: true)
    let reports = prepared.stream.reporting
    let writable = writableProgress(update)
    guard reports.reportsWithoutProgress || writable != nil else { return update }
    if skippingCredits, let destination, destination.itemID != item.id, case .watching = viewingState,
      let writable, let completed = writable.completingCredits(for: prepared) {
      pendingCredits = PendingCredits(destination: destination, file: fileReport, actual: writable,
        completed: completed, canSend: reports.sendCheck())
    } else {
      fileReport.finish(writable, on: reporter)
    }
    return update
  }

  /// App 离开前台，排在本次开始和切轨上报之后。
  func saveProgress() {
    guard !isStopped, scope.canContinue else { return }
    pendingCredits?.saveForBackground(on: reporter)
    guard isItemLoaded else { return }
    saveLocalPosition()
    guard let update = writableProgress(progressToSave()) else { return }
    fileReport.save(update, on: reporter)
  }

  private var reportedItem: PlaybackReporter.Item {
    .file(prepared.stream.item.id, on: prepared.connection)
  }

  /// 进度与测得片长的版本一起保留。只有确认新位置后才按当前版本重算。
  private func watchUpdate(at position: Double, stopping: Bool = false) -> PlaybackReporter.Update {
    mainProgress.held ?? .init(
      for: prepared, position: position, viewingStart: mainProgress.viewingStart, playerSeconds: player?.settledDuration,
      stopping: stopping)
  }

  #if TESTING
    func watchProgress(at position: Double) -> WatchProgress { watchUpdate(at: position).progress }
  #endif

  /// 用本次播放采样判断，片尾动作和进度上报收到同一采样的先后顺序不影响结果。
  func canAdoptPlayingPosition(_ position: Double) -> Bool {
    guard case .afterSeek(let first, _) = viewingState else { return true }
    guard let first else { return false }
    return position - first >= Self.minimumPlaybackAfterSeek
  }

  private func confirmViewingPosition(_ position: Double, isPlaying: Bool) {
    let returningToMain = mainProgress.isAwayFromMainTitle
    if returningToMain {
      if restoreClampedMainTitleIfNeeded() { return }
      if isPlayingSecondaryTitle {
        mainProgress.confirmSecondaryPosition(position)
        return
      }
      mainProgress.returnedToMainTitle()
      observeProgressNotices()
    }
    if case .afterSeek(let firstPlayingPosition, _) = viewingState {
      // 跳转后连续播满一小段才采用新位置，落在片尾里也一样：跳到片尾看几秒就退出、拖到最后几秒直接播完，
      // 都保留跳转前的进度；跳过尾声后接着看下去（含看完片尾）照常算看完。
      guard isPlaying, canAdoptPlayingPosition(position) else {
        let first = isPlaying ? min(firstPlayingPosition ?? position, position) : firstPlayingPosition
        viewingState = .afterSeek(firstPlayingPosition: first, latestPosition: position)
        return
      }
      viewingState = .watching
    }
    // 沿用当前载入代际的首个正片位置确认。请求受理、轨道就绪、首帧前退出都不产生版本记忆。
    let first = mainProgress.confirmed == nil
    if first, !isPlayingExtra { scope.confirmDiscFallback(prepared) }
    if first, !prepared.isTemporary, case .manual(let id) = prepared.version.preference,
      id == prepared.versionSource.id, !isPlayingExtra {
      versionStore.remember(
        id, for: currentFile, series: item.kind == .episode ? mainTrackIdentity : nil, in: mediaSources)
    }
    mainProgress.confirm(position)
    if first {
      settleCredits(advanced: !isPlayingExtra)
      recordMainPlaybackIfReady()
    }

    // 重试后可能在返回正片时才首次采用位置。已有会话才需要额外刷新正片状态。
    let event: PlaybackReportEvent
    if first, case .withProgress = prepared.stream.reporting {
      event = .start
    } else if returningToMain {
      event = .progress(.timeUpdate)
    } else {
      return
    }
    lastReportedPause = currentPauseState ?? lastReportedPause
    report(event, isPaused: lastReportedPause)
    if event == .start, lastReportedPause { report(.progress(.pause), isPaused: true) }
  }

  // MARK: - 播放器

  /// 首帧前可能改选版本，只观察真正出画的正片。换文件时取消订阅，迟到的旧回执不打扰新文件。
  private func observeProgressNotices() {
    guard switchTask == nil || prepared.resumePolicy != .moviePilotLocal else { return }
    guard isItemLoaded, progressNoticeObservation == nil, !mainProgress.isExtraVersion,
      !mainProgress.isAwayFromMainTitle else { return }
    if prepared.stream.capabilities.contains(.writesProgress), let message = bindingNotice?(prepared.connection) {
      onNotice?(message)
    }
    let target = prepared.connection.reportingIdentity
    progressNoticeObservation = prepared.stream.progressNotices.sink { [weak self] message in
      guard let self, self.scope.isActive, self.isItemLoaded, !self.isStopped else { return }
      guard let message else {
        self.explainedProgress = nil
        return
      }
      guard self.explainedProgress?.target != target || self.explainedProgress?.message != message else { return }
      self.explainedProgress = (target, message)
      self.onNotice?(message)
    }
    if let message = prepared.stream.primary.payload.disc?.selectionNotice { onNotice?(message) }
  }

  private func observe(_ player: AetherPlayer) {
    playerObservation = player.observe { [weak self] event, generation in
      self?.handle(event, generation: generation)
    }
    progressTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(Self.progressInterval))
        guard let self, !self.isStopped, !Task.isCancelled else { return }
        if self.player?.status == .playing { self.reportPeriodicProgress() }
      }
    }
  }

  func reportPeriodicProgress() {
    guard isItemLoaded, !mainProgress.isAwayFromMainTitle else { return }
    saveLocalPosition(periodic: true)
    report(.progress(.timeUpdate), isPaused: false)
  }

  /// 处理播放器事件（测试也直接调用它模拟播放器）。`generation` 是事件所属的那次载入（`AetherPlayer.generation`）：
  /// 换条目后才处理到的上一条目的失败或暂停不能算到新条目头上，直接丢弃。
  func handle(_ event: AetherPlayer.Event, generation: UInt64) {
    guard !isStopped, scope.canContinue, !mainProgress.hasFailed, generation == player?.generation else { return }
    switch event {
    case .failed(let failure):
      Logger.error(
        "[Playback] 版本 \(mediaSource.id) 播放失败: \(failure.kind ?? "unknown") \(failure.underlyingDomain ?? "") "
          + "\(failure.underlyingCode.map(String.init) ?? "") \(PlaybackEngineLog.redacted(failure.message))")
      let resolved = mainProgress.isStarting && player?.firstFrameAt == nil ? routes.resolvedFailure(failure) : failure
      let policy = PlaybackFailureMessage.firstFrameRecovery(for: resolved)
      // 音轨属于当前文件，任一段都可原位恢复。换版本的资格仍由起播状态决定。
      if isItemLoaded, policy == .retryAudio, retryAudioAfterNoOutput() { return }
      if player?.firstFrameAt != nil {
        mainProgress.didShowFrame()
        restart = nil
      }
      if tryNextRoute(failure) { return }
      let beforeFirstFrame = mainProgress.isStarting
      var message = resolved.kind == "bdmv" ? resolved.message : PlaybackFailureMessage.message(
        for: resolved, source: mediaSource, beforeFirstFrame: beforeFirstFrame)
      if beforeFirstFrame, let reason = prepared.stream.discAttempt?.fallbackReason {
        // 盘没读成，服务器也播不了这个文件夹时，只说读盘的原因。
        let discMessage = scope.failureMessage(for: reason)
        message = message == PlaybackFailureMessage.unsupportedDiscFolder
          ? discMessage : discMessage + "。原版本播放失败，" + message
      }
      // 首帧前恢复失败只更新面板原因。后续段的文件名和时钟都可能与所选版本不同。
      if restart != nil {
        cancelRestart()
        onInterruption?(.restartFailed(message))
        return
      }
      let canRestart = isItemLoaded && (!beforeFirstFrame || mainProgress.isRestarting)
      var recovery = isItemLoaded ? mainProgress.fail() : nil
      // 菜单切到花絮失败仍可回切原版本。没有可回切目标时，不把正片当作花絮的替代品。
      if isItemLoaded, beforeFirstFrame, !isPlayingExtra, !mainProgress.isRestarting, player?.firstFrameAt == nil,
        resolved.kind == "sourceRefused", resolved.underlyingCode == 404, prepared.stream.discAttempt?.triedDirectory != true,
        prepared.partIndex == 0, prepared.versionSource.isBluRayFolder, scope.apiService?.canOfferDiscSearch == true {
        recovery = .disc(then: recovery ?? .stop)
      } else if case .next = recovery {
        if !isPlayingExtra && prepared.stream.discAttempt == nil { forgetRememberedVersionIfNeeded(resolved) }
        if isPlayingExtra || (policy != .switchVersion && resolved.kind != "bdmv") { recovery = nil }
      }
      if canRestart {
        // 文件已经失效，立即结束它的服务器会话。等待用户选择期间不再上报或重复写回。
        let position = recoveryPosition
        let tracks = player?.restartSettings
        let update = endCurrentItem() ?? mainProgress.held
        interruption = Interruption(message: message, position: position, update: update, tracks: tracks)
      }
      onFailure?(Failure(message: message, recovery: recovery))
    case .statusChanged(.paused):
      handlePauseChange(isPaused: true)
    case .statusChanged(.playing):
      handlePauseChange(isPaused: false)
    case .seekStarted:
      if isItemLoaded, !isPlayingSecondaryTitle { viewingState = .afterSeek() }
    case .seekLanded(let position):
      if isPlayingSecondaryTitle {
        mainProgress.confirmSecondaryPosition(position)
      } else if case .afterSeek = viewingState {
        viewingState = .afterSeek(latestPosition: position)
      }
    case .positionConfirmed(let position, let isPlaying):
      guard isItemLoaded else { return }
      restart = nil
      if correctStartOvershootIfNeeded() { return }
      confirmViewingPosition(position, isPlaying: isPlaying)
    case .tracksConfirmed(let choice):
      guard isItemLoaded, !isPlayingExtra else { return }
      if let choice, player?.didConfirmInitialTracks == false {
        requestedTracks.removeRequest(for: choice)
      } else {
        requestedTracks = .init()
      }
      if let choice, let identity = mainTrackIdentity {
        let tracks = switch choice {
        case .audio: player?.audioTracks
        case .subtitle: player?.subtitleTracks
        }
        trackStore.remember(choice, for: identity.key, serverKey: identity.serverKey, tracks: tracks ?? [])
      }
      mainProgress.discTracksChanged(player?.reportedTracks ?? .init())
      let progress: PlaybackReportEvent.Progress = switch choice {
      case .audio: .audioTrackChange
      case .subtitle: .subtitleTrackChange
      case nil: .timeUpdate
      }
      report(.progress(progress), isPaused: player?.status == .paused, kind: .tracks)
    case .updated:
      if player?.firstFrameAt != nil {
        routes.receivedFirstFrame()
        mainProgress.didShowFrame()
        restart = nil
        observeProgressNotices()
      }
      if correctStartOvershootIfNeeded() { return }
      if restoreClampedMainTitleIfNeeded() { return }
      if let name = player?.consumeAudioLanguageChange() {
        onNotice?("原音轨无法播放，已改用「\(name)」")
      }
      if isItemLoaded, let startup, let loaded = player?.loadReturnedAt, let frame = player?.firstFrameAt {
        Logger.info(startup.summary(loaded: loaded, firstFrame: frame))
        self.startup = nil
      }
    case .statusChanged:
      break
    }
  }

  /// 时钟同步到达，状态通知可能还在主队列里。缓冲时 isPlaying 也为 false，不能据此判断暂停。
  private var currentPauseState: Bool? {
    switch player?.status {
    case .playing: false
    case .paused: true
    default: nil
    }
  }

  private func handlePauseChange(isPaused: Bool) {
    guard isItemLoaded, !mainProgress.isAwayFromMainTitle, isPaused != lastReportedPause else { return }
    // 过时的状态变化不能用刚确认的新位置写回。
    if case .withProgress(let reports) = prepared.stream.reporting {
      if let currentPauseState, currentPauseState != isPaused { return }
      if !isPaused { reports.playbackResumed() }
    }
    lastReportedPause = isPaused
    if isPaused { saveLocalPosition() }
    report(.progress(isPaused ? .pause : .unpause), isPaused: isPaused)
  }

  // MARK: - 首帧前自动换版与换音轨

  /// 可以自动换上的版本：明确标为花絮的和短片长被判成花絮的都不算，菜单里仍可手选。
  /// 只有片源确定不在了或 FFmpeg 认不出数据才遗忘；其它失败保留记忆，下次仍先试它。
  private func forgetRememberedVersionIfNeeded(_ failure: PlaybackFailure) {
    // 蓝光静态流的 404 不能证明盘已不存在，目录查找完整结束后才能作此判断。
    if prepared.versionSource.isBluRayFolder, failure.kind == "sourceRefused", failure.underlyingCode == 404 { return }
    guard !prepared.isTemporary, PlaybackFailureMessage.rememberedVersionAction(for: failure) == .forget,
      case .remembered(let id) = versionStore.preference(for: currentFile),
      id == prepared.version.uniqueSourceID
    else { return }
    if versionStore.forget(id, for: currentFile) {
      Logger.info("[Playback] 选版记忆 \(id) 已失效，下次恢复自动选版")
    } else {
      Logger.warning("[Playback] 选版记忆 \(id) 暂时无法清除，本次先跳过这个版本")
    }
  }

  /// 选轨记忆属于会话。引擎当前的换轨目标、失败列表及同片重载由播放器管理。
  private func retryAudioAfterNoOutput() -> Bool {
    guard let player, let failedID = player.failedAudioTrackID else { return false }
    if !isPlayingSecondaryTitle, let identity = mainTrackIdentity,
      let failedTrack = player.audioTracks.first(where: { $0.id == failedID })
    {
      let memory = trackStore.memory(for: identity.key, serverKey: identity.serverKey)
      if isRememberedAudio(memory, track: failedTrack, tracks: player.audioTracks) {
        if trackStore.forgetAudio(for: identity.key, serverKey: identity.serverKey) {
          Logger.info("[Playback] 自动换音轨：跳过失败音轨的选轨记忆")
        } else {
          Logger.warning("[Playback] 未能更新失败音轨的选轨记忆")
        }
      }
    }
    // 重载沿用画面落点；跳转观察期内的观看记录仍停在跳转前，光盘副标题也有自己的时钟。
    return player.retryAudio(after: failedID, at: recoveryPosition)
  }

  /// 记忆里那条音轨就是这次失败的那条？同特征的轨可能不止一条，只比特征会删掉没错的那条。
  private func isRememberedAudio(
    _ memory: TrackMemory, track: PlayerTrack, tracks: [PlayerTrack]
  ) -> Bool {
    guard memory.audio == TrackFeatures(track) else { return false }
    guard let ordinal = memory.audioOrdinal else {
      // 记住时同特征只有一条：现在仍只有一条才算命中，分不清时不动记忆。
      return tracks.filter { TrackFeatures($0) == TrackFeatures(track) }.count == 1
    }
    return ordinal == TrackMemory.Ordinal(track, in: tracks)
  }

  // MARK: - 上报（排进 `PlaybackReporter` 按顺序发送，调用方不等结果，失败只记日志）

  private func report(
    _ event: PlaybackReportEvent, isPaused: Bool, kind: PlaybackReporter.Kind = .progress
  ) {
    // Emby 的观看记录属于条目。花絮连开始、停止也不发，避免服务器自行更新正片进度。
    guard mainProgress.canReport(event, selected: player?.selectedDiscTitleID),
      prepared.stream.capabilities.contains(.reportsSession) else { return }
    let stream = prepared.stream
    let connection = prepared.connection
    let reports = stream.reporting
    let position: PlaybackReportPosition
    let update: PlaybackReporter.Update?
    let tracks: PlaybackTrackIndices
    switch reports {
    case .independent:
      position = .clock(event == .start ? mainProgress.start : currentSeconds)
      tracks = event == .start ? .init() : player?.reportedTracks ?? .init()
      update = nil
    case .withProgress:
      guard !mainProgress.isAwayFromMainTitle, let snapshot = writableProgress(progressToSave()) else { return }
      position = .progress(snapshot.progress)
      tracks = player?.reportedTracks ?? .init()
      update = snapshot
    }
    reporter.enqueue(event == .start ? .start : kind, for: reportedItem, destination: prepared.playbackDestination,
      update: update, reports: reports) {
      do {
        try await connection.report(event, for: stream, position: position, isPaused: isPaused, tracks: tracks)
      } catch {
        Logger.warning("[Playback] 播放状态上报：\(error.localizedDescription)")
      }
    }
  }

}

// MARK: - 正片进度保护

extension PlaybackSession {
  /// 正片进度保护：本次载入的起播点和确认位置，以及画面不是已确认位置的正片时，观看记录写回什么、上报和记忆
  /// 是否隔离。调用处只问这里，不再各自看片源的花絮标记、光盘标题或换版前的进度。每次载入条目（起播、换集、换版）新建一份。
  ///
  /// 文件时钟用于重开当前画面，正片落点用于换版，保留的观看记录只供原文件写回。
  /// 例如从头重播时，落点为零，首个确认位置到来前仍须保留原观看记录。
  fileprivate struct MainProgressGuard {
    /// 离开光盘正片标题后、回到正片并确认位置前的状态。期间不采用任何位置，正片位置停在离开时。
    struct DiscExcursion {
      let mainID: Int
      /// 停止上报用的轨道：离开时的正片轨道，回到正片后随切轨更新。
      var tracks: PlaybackTrackIndices
      /// 当前这次切标题载入是否按正片上下文打开（含续播点、外挂字幕和服务器轨道映射）。
      /// 请求副标题时为 false；若引擎将副标题请求夹取回主标题，须按正片上下文重载后才算回到正片。
      var loadedAsMain = false
      /// 副标题有自己的时钟，只用于重开当前标题。
      var secondaryPosition: Double?
    }

    /// 出画后失败仍要保存最后一次观看位置，首帧前失败只结束服务器播放会话。
    private enum Phase {
      case starting(PlaybackSwitch.Recovery)
      case restarting
      case playing
      case failedBeforeFrame(PlaybackSwitch.Recovery)
      case failedAfterFrame
    }

    private var phase: Phase
    var isStarting: Bool {
      if case .starting = phase { return true }
      return isRestarting
    }
    var isRestarting: Bool {
      if case .restarting = phase { return true }
      return false
    }
    var hasFailed: Bool {
      switch phase {
      case .failedBeforeFrame, .failedAfterFrame: true
      case .starting, .restarting, .playing: false
      }
    }
    var isPartSeek: Bool {
      if case .partSeek = intent { return true }
      return false
    }

    func canWriteProgress(for reporting: PlaybackReporting) -> Bool {
      if case .failedBeforeFrame = phase { return false }
      if case .failedAfterFrame = phase, held == nil, position == 0 {
        // 这类流的 Start 已采用确认的零位置，Stop 必须能用同一份进度结束会话。
        guard case .withProgress = reporting, confirmed != nil else { return false }
      }
      guard !isRestarting, !isExtraVersion else { return false }
      return !requiresConfirmation || confirmed != nil
    }

    func canReport(_ event: PlaybackReportEvent, selected: Int?) -> Bool {
      // 重试副标题也会取得新的播放会话。开始和停止都用冻结的正片位置，中途不上报副标题的时间。
      !hasFailed && !isExtraVersion && (event == .start || !isOnSecondaryTitle(selected: selected))
    }

    mutating func didShowFrame() {
      if isStarting { phase = .playing }
    }

    mutating func fail() -> PlaybackSwitch.Recovery? {
      switch phase {
      case .starting(let action):
        phase = .failedBeforeFrame(action)
        if case .stop = action { return nil }
        return action
      case .restarting:
        phase = .failedBeforeFrame(.stop)
        return nil
      case .playing:
        phase = .failedAfterFrame
        return nil
      case .failedBeforeFrame, .failedAfterFrame:
        return nil
      }
    }

    /// 手选失败只回到最近出画的版本。无法唯一定位时，连续手选也不能恢复自动换版。
    private func manualRecovery(
      leaving playback: PreparedPlayback, for next: PreparedPlayback, measured: Double?
    ) -> PlaybackSwitch.Recovery {
      switch phase {
      case .playing:
        let source = playback.versionSource
        let disc = playback.stream.primary.payload.disc
        guard disc != nil || (playback.version.uniqueSourceID != nil && playback.stream.version.uniqueSourceID != nil
          && (source.id != next.versionSource.id || next.stream.primary.payload.disc != nil)) else { return .stop }
        return .previous(.init(
          item: playback.item, identity: playback.version.identity, partIndex: playback.partIndex,
          file: playback.stream.version.identity, name: playback.displayedVersionName, position: position,
          mainPosition: retainedMainPosition ?? position, measurement: playback.measurement(playerSeconds: measured),
          disc: disc, discAttempt: playback.stream.discAttempt))
      case .starting(let policy), .failedBeforeFrame(let policy):
        switch policy {
        case .stop, .disc: return .stop
        case .previous(let target):
          if target.disc != nil || next.stream.primary.payload.disc != nil { return policy }
          return target.identity.sourceID == next.versionSource.id ? .stop : policy
        case .next(let attempted): return .automatic(for: next, attempted: attempted)
        }
      case .restarting, .failedAfterFrame:
        return .stop
      }
    }

    private let itemID: String
    private let progressKey: PlaybackProgressKey
    /// 当前片源明确标为花絮：不写回观看记录，也不放开保留进度。
    let isExtraVersion: Bool
    let intent: PlaybackPosition
    private var requiresConfirmation: Bool
    /// 确认新正片之前保留换版时请求的原位置。短版本裁剪、花絮时钟都不能修改它。
    private(set) var retainedMainPosition: Double?
    /// 本次载入的起播点。
    private(set) var start: Double
    /// 同源重试只重开文件，是否从片尾之前看过来仍按本次观看的原始起点判断。
    private var startBeforeInterruption: Double?
    var viewingStart: Double { startBeforeInterruption ?? start }
    var needsMeasuredDuration: Bool { isPartSeek || startBeforeInterruption != nil }
    /// 当前文件最近采用的位置。花絮也有自己的进度，但不解除正片保护。
    private(set) var confirmed: Double?
    /// 保护期间写回的条目观看进度，只放正片的进度。
    private(set) var held: PlaybackReporter.Update?
    private(set) var disc: DiscExcursion?
    /// 起播点上次按哪个片长核对过。
    private var checkedDuration: Double?

    private init(_ playback: PreparedPlayback, initialPosition: Double? = nil) {
      let transition = playback.transition
      itemID = playback.stream.item.id
      progressKey = playback.progressKey
      held = playback.pendingUpdate
      isExtraVersion = playback.isExtraVersion
      let resolved = transition.resolve(in: playback)
      intent = resolved.intent
      if case .partSeek = intent { requiresConfirmation = true } else { requiresConfirmation = false }
      start = initialPosition ?? resolved.seconds
      // MP 可在交付第一条播放地址前就已换版，初次创建播放器同样要继承已试片源。
      if case .retry(let attempted) = transition.operation {
        phase = .starting(.automatic(for: playback, attempted: attempted))
      } else {
        phase = .starting(.automatic(for: playback))
      }
      switch transition.operation {
      case .restore(let target):
        retainedMainPosition = target.mainPosition
      case .restart(.sameFile):
        break
      default:
        // 花絮没有正片时钟。正片从头播放时也要保留零点，不能等花絮出画后再取它的位置。
        retainedMainPosition = intent.requestedMainPosition ?? (isExtraVersion ? 0 : nil)
        if isExtraVersion { start = 0 }
      }
    }

    static func firstLoad(_ playback: PreparedPlayback, at position: Double) -> Self {
      var result = Self(playback, initialPosition: position)
      if playback.isExtraVersion { result.holdResumePoint(position) }
      return result
    }

    func replacing(
      with next: PreparedPlayback, ended: PlaybackReporter.Update?, leaving previous: PreparedPlayback, measured: Double?
    ) -> Self {
      var result = Self(next)
      if !next.isIndependentDisc, !previous.isIndependentDisc {
        result.inheritProgress(from: self, ended: ended, playback: next)
      }
      // 同一版本从失败的原流切到目录，不能丢掉手动换版的回切目标或已经尝试的文件。
      if case .failedBeforeFrame(let fallback) = phase, next.stream.discAttempt?.readsDirectory == true,
        previous.version.identity == next.version.identity {
        result.phase = .starting(fallback)
        return result
      }
      switch next.transition.operation {
      case .part, .item, .retry:
        break
      case .version:
        result.phase = .starting(manualRecovery(leaving: previous, for: next, measured: measured))
      case .restore:
        result.phase = .starting(.stop)
      case .restart(let mode):
        result.phase = .restarting
        if mode == .sameFile {
          result.startBeforeInterruption = viewingStart
          result.disc = disc
          result.retainedMainPosition = retainedMainPosition
          if disc != nil { result.start = position }
        }
      }
      return result
    }

    /// 同一写入目标在交接时的记录比取流前冻结的更新。不同文件只保护目标文件自己的记录。
    private mutating func inheritProgress(
      from previous: Self, ended: PlaybackReporter.Update?, playback: PreparedPlayback
    ) {
      let sameOwner = itemID == previous.itemID && progressKey.sharesProgress(with: previous.progressKey, fileID: itemID)
      if sameOwner {
        held = previous.held ?? ended ?? held
        if previous.requiresConfirmation && previous.confirmed == nil { requiresConfirmation = true }
      }
      switch playback.transition.operation {
      case .item:
        if case .fixed = playback.transition.start { holdResumePoint(playback.savedPosition) }
      case .part:
        break
      case .version, .retry, .restore, .restart:
        if !sameOwner { requiresConfirmation = true }
        if case .retry = playback.transition.operation { holdResumePoint(playback.savedPosition) }
      }
    }

    /// 当前文件的时钟。离开盘内主标题时冻结，副标题另有自己的时钟。
    var position: Double { PlaybackSession.reportedPosition(confirmed: confirmed, startPosition: start) }

    /// 离开了光盘正片标题，还没回到正片并确认位置：定时进度和暂停不上报。
    var isAwayFromMainTitle: Bool { disc != nil }

    /// 引擎尚未按正片上下文回到主标题（`selected` 是引擎当前选中的标题）。
    func isOnSecondaryTitle(selected: Int?) -> Bool {
      guard let disc else { return false }
      return !disc.loadedAsMain || selected != disc.mainID
    }

    /// 画面不是条目的正片：花絮版本或光盘副标题。
    func isAwayFromMain(selected: Int?) -> Bool {
      isExtraVersion || isOnSecondaryTitle(selected: selected)
    }

    /// 条目交给播放器：本次载入采用位置前，退出和退后台都写回起播时的续播点。同一版本正常续播和换版到更短的片源，
    /// 都不能拿当前版本的时长去判「看完」；引擎读到片长、更新回调还在主队列时退后台的窗口也由它兜住。
    mutating func holdResumePoint(_ saved: Double? = nil) {
      let position = saved ?? start
      guard position > 0, held == nil else { return }
      held = .init(target: progressKey, progress: Self.resumePoint(itemID, position), measurement: nil)
    }

    /// 采用一个正片位置。正片版本由此放开保留进度，起播点核对也到此结束。
    mutating func confirm(_ position: Double) {
      didShowFrame()
      confirmed = position
      if !isExtraVersion {
        held = nil
        retainedMainPosition = nil
      }
    }

    /// 引擎报出片长后核对起播点：只在本次载入第一次采用位置之前、仍在正片标题上时核对，同一份片长只核对一次。
    /// 确认之后片长再变也不重载，不会打断正在看的画面，也不会把进度退回起播时的续播点。
    mutating func startOvershoots(duration: Double) -> Bool {
      guard confirmed == nil, disc == nil, duration > 0, duration != checkedDuration else { return false }
      checkedDuration = duration
      if startBeforeInterruption != nil { return start >= duration }
      return intent.restarts(from: start, duration: duration)
    }

    /// 起播点越界后从头重载。只在采用位置前发生（见 `startOvershoots`），续播点在条目交给播放器时已经保留
    /// （`holdResumePoint`），重载后采用位置前仍写回它。
    mutating func restartFromBeginning() {
      start = 0
      startBeforeInterruption = nil
    }

    /// 离开光盘正片标题。没有保留进度时改为保留离开时的正片进度（花絮版本不写回，不保留）。
    mutating func leaveMainTitle(_ mainID: Int, update: PlaybackReporter.Update, tracks: PlaybackTrackIndices) {
      guard disc == nil else { return }
      if !isExtraVersion { held = update }
      if retainedMainPosition == nil { retainedMainPosition = position }
      disc = DiscExcursion(mainID: mainID, tracks: tracks)
    }

    mutating func loadingDiscTitle(asMain: Bool) {
      disc?.loadedAsMain = asMain
      disc?.secondaryPosition = nil
    }

    mutating func confirmSecondaryPosition(_ position: Double) {
      disc?.secondaryPosition = position
    }

    mutating func discTracksChanged(_ tracks: PlaybackTrackIndices) { disc?.tracks = tracks }

    /// 引擎已按正片上下文回到正片标题并报出位置。保留进度随后在采用位置时放开。
    mutating func returnedToMainTitle() { disc = nil }

    private static func resumePoint(_ itemID: String, _ position: Double) -> WatchProgress {
      WatchProgress(itemID: itemID, completed: false, positionSeconds: position, durationSeconds: nil, playedAt: Date())
    }
  }
}

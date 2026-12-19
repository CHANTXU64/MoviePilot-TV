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
    case afterSeek(firstPlayingPosition: Double?)
  }

  let id = UUID()
  /// 在播放界面出现时创建，未展示就不启动解码。
  private(set) var player: AetherPlayer?
  /// 当前条目已经记进日志的 FFmpeg 警告和错误条数（见 `recordEngineLog`）。
  private var loggedEngineMessages = 0
  /// 登记给引擎在系统日志里遮盖的值（见 `PlaybackEngineLog.register`），换条目或停止时注销。
  private var registeredLogSecrets: [String] = []
  /// 播放出错时回调提示文字。正常播完由播放界面处理（自动播下一集或退出）。
  var onFailure: ((String) -> Void)?
  /// 按集播放时，播放界面的队列从这里取上一集、下一集和同季列表。
  weak var episodeQueue: (any EpisodeQueueProviding)?

  private var prepared: PreparedPlayback
  private(set) var partLoad: Task<Void, Never>?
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

  var trackKey: TrackMemoryStore.Key? {
    isPlayingExtra ? nil : mainTrackIdentity?.key
  }

  private var mainTrackIdentity: TrackMemoryStore.Identity? {
    guard !mainProgress.isExtraVersion else { return nil }
    return TrackMemoryStore.Identity(
      item: item, server: connection.serverName,
      workTMDBID: episode?.context.tmdbID ?? prepared.workTMDBID)
  }

  init(
    prepared: PreparedPlayback, startPosition: Double, reporter: PlaybackReporter,
    trackStore: TrackMemoryStore, versionStore: PlaybackVersionStore = .disabled, startup: PlaybackStartup
  ) {
    self.trackStore = trackStore
    self.versionStore = versionStore
    self.startup = startup
    #if TESTING
      startupPrewarmForTesting = startup.prewarm
    #endif
    self.prepared = prepared
    mainProgress = .firstLoad(itemID: prepared.stream.item.id, isExtra: prepared.isExtraVersion, resumeAt: startPosition)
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
  var streamURL: URL? { prepared.streamURL }
  var titles: (primary: String, secondary: String?) { prepared.titles }
  /// 以下供播放界面的信息、章节、队列等面板使用。
  var playback: PreparedPlayback { prepared }
  var connection: any MediaServerConnection { prepared.connection }
  var userID: String { prepared.connection.userID }
  var item: ServerMediaItem { prepared.item }
  var episode: QueuedEpisode? { prepared.episode }
  var mediaSource: ServerMediaSource { prepared.stream.source }
  var mediaSources: [ServerMediaSource] { prepared.versionSources }
  var startSeconds: Double { mainProgress.start }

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
    Logger.warning("[Playback] ffmpeg \(PlaybackLog.redacted(text))")
    if loggedEngineMessages == Self.engineLogLimit {
      Logger.warning("[Playback] FFmpeg 在这个条目上已经记了 \(Self.engineLogLimit) 条警告和错误，后面的不再记")
    }
  }

  static let engineLogLimit = 50

  private var currentSeconds: Double { mainProgress.position }

  /// 首帧前退出时，继续使用起播位置作为观看进度。
  nonisolated static func reportedPosition(confirmed: Double?, startPosition: Double) -> Double {
    let seconds = confirmed ?? startPosition
    return seconds.isFinite ? max(0, seconds) : 0
  }

  /// 起播当前条目：播放界面出现时，以及换条目后各调用一次。
  func start(onParts: @escaping ([PlaybackPart]) -> Void = { _ in }) {
    guard !isStopped, !isItemLoaded, scope.canContinue else { return }
    let player = makePlayer()
    if playerObservation == nil { observe(player) }
    PlaybackEngineLog.attach(self)
    PlaybackEngineLog.unregister(registeredLogSecrets)
    let payload = prepared.stream.primary.payload
    registeredLogSecrets = PlaybackEngineLog.register(secretsIn: payload)
    let startPosition = mainProgress.start
    player.load(
      payload, startTime: startPosition > 0 ? startPosition : nil,
      selection: trackSelection(forMainTitle: true))
    guard !isStopped else { return }
    itemDidLoad()
    if prepared.needsParts {
      let original = prepared
      partLoad = Task { [weak self, scope] in
        let resolved = try? await scope.includingParts(
          original.item, on: original.connection, versionItemID: original.versionSource.itemID)
        guard let self, !Task.isCancelled else { return }
        self.partLoad = nil
        guard let resolved, scope.canContinue else { return }
        self.prepared.item = resolved
        onParts(resolved.parts)
      }
    } else {
      onParts(item.parts)
    }
  }

  /// 末段正常结束时，上一段的停止写回可能还在队列里。使用本次交接时保存的位置。
  var canAdvanceAfterLastPart: Bool {
    guard let index = prepared.currentPartIndex else { return true }
    return item.parts[..<index].allSatisfy(\.completed) && watchProgress(at: currentSeconds).completed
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

  private func trackSelection(forMainTitle: Bool) -> TrackSelectionPolicy {
    let identity = forMainTitle ? mainTrackIdentity : nil
    return TrackSelectionPolicy(
      source: forMainTitle ? mediaSource : nil, settings: trackStore.settings,
      memory: trackStore.memory(for: identity?.key, serverKey: identity?.serverKey))
  }

  /// 切光盘标题只重建引擎管线。返回正片时直接从保存的位置打开，避免先从头播放再与自动换轨争抢跳转。
  @discardableResult
  func selectDiscTitle(_ id: Int) -> Bool {
    guard isItemLoaded, !isStopped, let player, player.isPlaybackReady, !player.isSeeking,
      let current = player.selectedDiscTitleID, current != id, player.discTitles.contains(where: { $0.id == id })
    else { return false }
    if !mainProgress.isAwayFromMainTitle {
      // 先算好再交给 `mainProgress`：它变更期间不能再回头读自己。
      let progress = measuredProgress(at: currentSeconds)
      mainProgress.leaveMainTitle(current, progress: progress, tracks: player.reportedTracks)
      saveProgress()
    }
    loadDiscTitle(id, asMain: id == mainProgress.disc?.mainID, on: player)
    return true
  }

  private func loadDiscTitle(_ id: Int, asMain: Bool, on player: AetherPlayer) {
    mainProgress.loadingDiscTitle(asMain: asMain)
    if asMain { viewingState = .watching }
    var payload = prepared.stream.primary.payload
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

  /// 片源自己没带片长时（起播前可能借了条目时长，也可能完全未知），载入返回、引擎报出片长后按起播点的来源
  /// 核对一次（规则见 `MainProgressGuard.restarts`），越界则从头重载。否则退后台或退出时，这段没看过的位置
  /// 会配上短版的时长被判成看完，写回 `Played = true` 并清掉续播点。片源带了片长的，起播前已按同一规则用它
  /// 判过，这里不再核对。
  /// 核对只在本次载入第一次确认位置之前进行，见 `MainProgressGuard.startOvershoots`。
  @discardableResult
  private func correctStartOvershootIfNeeded() -> Bool {
    guard !isStopped, isItemLoaded, let player,
      (prepared.stream.source.runtimeSeconds ?? 0) <= 0,
      let duration = player.settledDuration,
      mainProgress.startOvershoots(duration: duration)
    else { return false }
    Logger.info("[Playback] 起播位置超出实际片长，从头播放")
    mainProgress.restartFromBeginning()
    viewingState = .watching
    lastReportedPause = false
    player.load(prepared.stream.primary.payload, startTime: nil, selection: trackSelection(forMainTitle: true))
    return true
  }

  /// 当前条目已交给播放器：上报开始，之后的暂停、进度和停止也要上报。
  private func itemDidLoad() {
    isItemLoaded = true
    // 接段从头播，确认观看前仍保留目标段的旧位置（包括不足续播门槛的位置）。
    if let index = prepared.currentPartIndex, !item.parts[index].completed {
      mainProgress.holdResumePoint(item.parts[index].position)
    } else {
      mainProgress.holdResumePoint()
    }
    report(.start, isPaused: false, position: mainProgress.start)
  }

  /// 测试用：不启动播放器，直接进入条目已交给播放器之后的上报流程。
  func itemDidLoadForTesting() { itemDidLoad() }

  /// 换成另一集或另一个版本：当前条目照常上报停止并保存进度，新条目等播放界面调用 `start()` 后起播。
  /// 电视保持当前显示模式；播放器交给下一次载入原位替换，旧画面保留到新条目就绪，不出现黑帧。
  func replaceItem(
    with next: PreparedPlayback, startPosition: Double, startup: PlaybackStartup, switchingPart: Bool = false
  ) {
    guard !isStopped else { return }
    let sameItem = next.stream.item.id == prepared.stream.item.id && next.connection.serverName == connection.serverName
      && next.connection.userID == userID
    // 同条目换版带上保留的正片进度，起播也优先接它的位置；没有保留进度时，带上刚结束那一版的进度。
    let held = sameItem ? mainProgress.held : nil
    let endedProgress = endCurrentItem()
    player?.handOverForItemReplacement()
    loggedEngineMessages = 0
    self.startup = startup
    let previousIndex = prepared.currentPartIndex
    prepared = next
    if switchingPart {
      if let previousIndex, let endedProgress {
        prepared.item.parts[previousIndex].record(endedProgress)
      }
      mainProgress = .firstLoad(itemID: next.stream.item.id, isExtra: false, resumeAt: startPosition)
    } else {
      mainProgress = .replacing(
        itemID: next.stream.item.id, isExtra: next.isExtraVersion, runtime: next.stream.source.runtimeSeconds,
        at: held?.positionSeconds ?? startPosition, carrying: sameItem ? (held ?? endedProgress) : nil)
    }
    viewingState = .watching
    lastReportedPause = false
  }

  func stop() {
    guard !isStopped else { return }
    isStopped = true
    endCurrentItem()
    playerObservation = nil
    settingsObservation = nil
    progressTask?.cancel()
    progressTask = nil
    player?.stop()
    PlaybackEngineLog.detach(self)
    PlaybackEngineLog.unregister(registeredLogSecrets)
    registeredLogSecrets = []
    onFailure = nil
  }

  /// 上报当前条目停止并保存观看进度；位置和时长须在播放器停止前读取。
  @discardableResult
  private func endCurrentItem() -> WatchProgress? {
    partLoad?.cancel()
    partLoad = nil
    guard isItemLoaded else { return nil }
    isItemLoaded = false
    guard !mainProgress.isExtraVersion else { return nil }
    // 同时冻结当前流的位置和要写回的进度，后者可能仍保留上一版本的续播点。
    let position = currentSeconds
    let progress = watchProgress(at: position)
    let ending = PlaybackEnd(
      stream: prepared.stream, positionSeconds: position, progress: progress,
      tracks: mainProgress.disc?.tracks ?? player?.reportedTracks ?? .init())
    enqueueFinish(ending)
    return progress
  }

  /// 不结束播放，只写回当前条目的观看进度（App 离开前台时）。
  func saveProgress() {
    guard !isStopped, isItemLoaded, !mainProgress.isExtraVersion, scope.canContinue,
      prepared.stream.capabilities.contains(.writesProgress)
    else { return }
    // 排在已发起的开始和切轨上报之后。后台可能直接被回收，不能等到 stop 才恢复续播点。
    let progress = watchProgress(at: currentSeconds)
    let stream = prepared.stream
    let connection = prepared.connection
    reporter.enqueue(.saveProgress, for: reportedItem) { [scope, key = prepared.additionalPartKey] in
      await connection.saveProgress(stream, progress: progress)
      scope.invalidateParts(afterWriting: key)
    }
  }

  private var reportedItem: PlaybackReporter.Item {
    PlaybackReporter.Item(
      server: prepared.connection.reportingServer, userID: prepared.connection.userID, itemID: prepared.stream.item.id)
  }

  /// 停在 `position` 时要写回的观看进度：正片进度保护期间写回保留的那份，否则按当前版本计算
  /// （测试也直接调用：测试里播放器不会真的播到这个位置）。
  func watchProgress(at position: Double) -> WatchProgress {
    mainProgress.held ?? measuredProgress(at: position)
  }

  /// 按当前版本的片长计算停在 `position` 的观看进度。
  private func measuredProgress(at position: Double) -> WatchProgress {
    let duration = prepared.durationSeconds(playerSeconds: player?.duration)
    let completion = completionSeconds(duration: duration)
    // 从服务端记录的片尾位置续播时，按通常的 90% 判定，避免一打开就清掉续播点。
    let hasReachedCredits = completion.map { mainProgress.start < $0 && position >= $0 } ?? false
    return WatchProgress(
      itemID: prepared.stream.item.id,
      completed: hasReachedCredits || PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration),
      positionSeconds: position, durationSeconds: duration,
      playedAt: Date())
  }

  private func completionSeconds(duration: Double?) -> Double? {
    PlaybackResumePolicy.completionSeconds(
      durationSeconds: duration, creditsStartSeconds: prepared.stream.source.creditsStartSeconds)
  }

  private func confirmViewingPosition(_ position: Double, isPlaying: Bool) {
    if case .afterSeek(let firstPlayingPosition) = viewingState {
      guard isPlaying else { return }
      // 跳转后连续播满一小段才采用新位置，落在片尾里也一样：跳到片尾看几秒就退出、拖到最后几秒直接播完，
      // 都保留跳转前的进度；跳过尾声后接着看下去（含看完片尾）照常算看完。
      let first = min(firstPlayingPosition ?? position, position)
      guard position - first >= Self.minimumPlaybackAfterSeek else {
        viewingState = .afterSeek(firstPlayingPosition: first)
        return
      }
      viewingState = .watching
    }
    // 沿用当前载入代际的首个正片位置确认。请求受理、轨道就绪、首帧前退出都不产生版本记忆。
    if mainProgress.confirmed == nil, case .manual(let id) = prepared.stream.versionPreference,
      id == mediaSource.id, !isPlayingExtra {
      versionStore.remember(id, for: currentFile)
    }
    mainProgress.confirm(position)
  }

  // MARK: - 播放器

  private func observe(_ player: AetherPlayer) {
    playerObservation = player.observe { [weak self] event, generation in
      self?.handle(event, generation: generation)
    }
    progressTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(Self.progressInterval))
        guard let self, !self.isStopped, !Task.isCancelled else { return }
        if self.isItemLoaded, !self.mainProgress.isAwayFromMainTitle, self.player?.status == .playing {
          self.report(.progress(.timeUpdate), isPaused: false, position: self.currentSeconds)
        }
      }
    }
  }

  /// 处理播放器事件（测试也直接调用它模拟播放器）。`generation` 是事件所属的那次载入（`AetherPlayer.generation`）：
  /// 换条目后才处理到的上一条目的失败或暂停不能算到新条目头上，直接丢弃。
  func handle(_ event: AetherPlayer.Event, generation: UInt64) {
    guard !isStopped, scope.canContinue, generation == player?.generation else { return }
    switch event {
    case .failed(let failure):
      var offersVersionHint = false
      if isItemLoaded, mainProgress.confirmed == nil, player?.firstFrameAt == nil, !isPlayingExtra,
        case .remembered(let id) = prepared.stream.versionPreference, id == mediaSource.id
      {
        switch PlaybackFailureMessage.rememberedVersionAction(for: failure) {
        case .forget:
          if !versionStore.forget(id, for: currentFile) {
            offersVersionHint = PlaybackVersionPolicy.playable(mediaSources).contains { $0.source.id != id && $0.role != .extra }
          }
        case .keepOfferingSwitch:
          // 条目没有别的可播正片版本时，清了记忆也换不了版本，不提示。
          offersVersionHint = PlaybackVersionPolicy.playable(mediaSources).contains { $0.source.id != id && $0.role != .extra }
        case .keep:
          break
        }
      }
      Logger.error(
        "[Playback] 播放失败: \(failure.kind ?? "unknown") \(failure.underlyingDomain ?? "") "
          + "\(failure.underlyingCode.map(String.init) ?? "") \(PlaybackLog.redacted(failure.message))")
      let message = PlaybackFailureMessage.message(
        for: failure, source: mediaSource, beforeFirstFrame: player?.firstFrameAt == nil)
      onFailure?(offersVersionHint ? PlaybackFailureMessage.withRememberedVersionHint(message) : message)
    case .statusChanged(.paused):
      handlePauseChange(isPaused: true)
    case .statusChanged(.playing):
      handlePauseChange(isPaused: false)
    case .seekStarted:
      if isItemLoaded, !isPlayingSecondaryTitle { viewingState = .afterSeek(firstPlayingPosition: nil) }
    case .positionConfirmed(let position, let isPlaying):
      guard isItemLoaded else { return }
      if correctStartOvershootIfNeeded() { return }
      if mainProgress.isAwayFromMainTitle {
        if restoreClampedMainTitleIfNeeded() { return }
        guard !isPlayingSecondaryTitle else { return }
        mainProgress.returnedToMainTitle()
        confirmViewingPosition(position, isPlaying: isPlaying)
        lastReportedPause = player?.status == .paused
        report(.progress(.timeUpdate), isPaused: lastReportedPause, position: currentSeconds)
        return
      }
      confirmViewingPosition(position, isPlaying: isPlaying)
    case .tracksConfirmed(let choice):
      guard isItemLoaded, !isPlayingExtra else { return }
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
      report(.progress(progress), isPaused: player?.status == .paused, position: currentSeconds, kind: .tracks)
    case .updated:
      if correctStartOvershootIfNeeded() { return }
      if restoreClampedMainTitleIfNeeded() { return }
      if isItemLoaded, let startup, let loaded = player?.loadReturnedAt, let frame = player?.firstFrameAt {
        Logger.info(startup.summary(loaded: loaded, firstFrame: frame))
        self.startup = nil
      }
    case .statusChanged:
      break
    }
  }

  private func handlePauseChange(isPaused: Bool) {
    guard isItemLoaded, !mainProgress.isAwayFromMainTitle, isPaused != lastReportedPause else { return }
    lastReportedPause = isPaused
    report(.progress(isPaused ? .pause : .unpause), isPaused: isPaused, position: currentSeconds)
  }

  // MARK: - 上报（排进 `PlaybackReporter` 按顺序发送，调用方不等结果，失败只记日志）

  private func report(
    _ event: PlaybackReportEvent, isPaused: Bool, position: Double, kind: PlaybackReporter.Kind = .progress
  ) {
    // Emby 的观看记录属于条目。花絮连开始、停止也不发，避免服务器自行更新正片进度。
    guard !isPlayingExtra, prepared.stream.capabilities.contains(.reportsSession) else { return }
    let stream = prepared.stream
    let connection = prepared.connection
    let tracks = event == .start ? PlaybackTrackIndices() : player?.reportedTracks ?? .init()
    reporter.enqueue(event == .start ? .start : kind, for: reportedItem) {
      await Self.send(event, for: stream, positionSeconds: position, isPaused: isPaused, tracks: tracks, connection: connection)
    }
  }

  private static func send(
    _ event: PlaybackReportEvent, for stream: PreparedStream, positionSeconds: Double, isPaused: Bool,
    tracks: PlaybackTrackIndices, connection: any MediaServerConnection
  ) async {
    do {
      try await connection.report(event, for: stream, positionSeconds: positionSeconds, isPaused: isPaused, tracks: tracks)
    } catch {
      Logger.warning("[Playback] 播放状态上报：\(error.localizedDescription)")
    }
  }

  /// 停止上报和观看进度写回交给连接，按流级能力位决定这次播放有没有可写的部分。
  private func enqueueFinish(_ ending: PlaybackEnd) {
    let caps = ending.stream.capabilities
    guard caps.contains(.reportsSession) || caps.contains(.writesProgress) else { return }
    let connection = prepared.connection
    reporter.enqueue(.finish, for: reportedItem) { [scope, key = prepared.additionalPartKey] in
      await connection.finish(ending)
      scope.invalidateParts(afterWriting: key)
    }
  }
}

// MARK: - 正片进度保护

extension PlaybackSession {
  /// 正片进度保护：本次载入的起播点和确认位置，以及画面不是已确认位置的正片时，观看记录写回什么、上报和记忆
  /// 是否隔离。调用处只问这里，不再各自看片源的花絮标记、光盘标题或换版前的进度。每次载入条目（起播、换集、换版）新建一份。
  ///
  /// 写回用的保留进度 `held` 只有一份，当前版本的正片第一次采用位置后放开，覆盖三种情形：
  /// - 起播或换版后还没确认位置：保留条目续播点，或同条目换版前的正片进度。首帧前引擎时钟是 0，新版片长也可能
  ///   让旧位置提前达到已看阈值，都不能拿来重算。
  /// - 明确标注的花絮版本：从头播，保留正片进度，切回同一条目的正片时从这里恢复；花絮的位置不能放开它。
  /// - 光盘离开正片标题（`disc`）：光盘内的标题共用同一个 Emby 会话，保留离开时的正片进度和轨道。回到正片后
  ///   先按正片上下文重新确认位置，期间停止、后台保存和换版都不从另一个标题补数据。
  fileprivate struct MainProgressGuard {
    /// 起播点从哪来，决定它在实际片长下是否从头播，见 `restarts(from:duration:intent:)`。
    enum StartIntent {
      /// 首次起播接条目的续播点。
      case resume
      /// 播放中换版、换集沿用的位置。
      case carryOver
    }

    /// 离开光盘正片标题后、回到正片并确认位置前的状态。期间不采用任何位置，正片位置停在离开时。
    struct DiscExcursion {
      let mainID: Int
      /// 停止上报用的轨道：离开时的正片轨道，回到正片后随切轨更新。
      var tracks: PlaybackTrackIndices
      /// 当前这次切标题载入是否按正片上下文打开（含续播点、外挂字幕和服务器轨道映射）。
      /// 请求副标题时为 false；若引擎将副标题请求夹取回主标题，须按正片上下文重载后才算回到正片。
      var loadedAsMain = false
    }

    let itemID: String
    /// 当前片源明确标为花絮：不写回观看记录，也不放开保留进度。
    let isExtraVersion: Bool
    private let intent: StartIntent
    /// 本次载入的起播点。
    private(set) var start: Double
    /// 本次载入最近采用的正片位置。
    private(set) var confirmed: Double?
    /// 保护期间写回的条目观看进度，只放正片的进度。
    private(set) var held: WatchProgress?
    private(set) var disc: DiscExcursion?
    /// 起播点上次按哪个片长核对过。
    private var checkedDuration: Double?

    private init(itemID: String, isExtraVersion: Bool, intent: StartIntent, start: Double, held: WatchProgress?) {
      self.itemID = itemID
      self.isExtraVersion = isExtraVersion
      self.intent = intent
      self.start = start
      self.held = held
    }

    /// 首次起播接条目的续播点。直接打开花絮时从头播，续播点留作正片进度。
    static func firstLoad(itemID: String, isExtra: Bool, resumeAt position: Double) -> Self {
      Self(
        itemID: itemID, isExtraVersion: isExtra, intent: .resume, start: isExtra ? 0 : position,
        held: isExtra ? resumePoint(itemID, position) : nil)
    }

    /// 播放中换集、换版沿用 `position`；花絮或达到目标已知片长时从头播。同条目换版带上 `carried` 正片进度。
    static func replacing(
      itemID: String, isExtra: Bool, runtime: Double?, at position: Double, carrying carried: WatchProgress?
    ) -> Self {
      let restarts = isExtra || runtime.map { Self.restarts(from: position, duration: $0, intent: .carryOver) } == true
      return Self(
        itemID: itemID, isExtraVersion: isExtra, intent: .carryOver, start: restarts ? 0 : position, held: carried)
    }

    /// 起播点在片长 `duration` 下是否从头播。首次起播接续播点时过 90% 算看完，和条目续播规则一致（不带片尾标记：
    /// 从片尾标记之后续播是既有行为）；播放中换版沿用的位置达到或超过片长才从头播。
    /// 片长是服务器先给的还是引擎读出的，都按同一规则。
    static func restarts(from position: Double, duration: Double, intent: StartIntent) -> Bool {
      guard position > 0, duration > 0 else { return false }
      switch intent {
      case .resume: return PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration)
      case .carryOver: return position >= duration
      }
    }

    /// 正片位置：本次载入采用过的位置，没有时是起播点（首帧前退出也写回起播点）。离开光盘正片标题期间停在离开时。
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
      held = Self.resumePoint(itemID, position)
    }

    /// 采用一个正片位置。正片版本由此放开保留进度，起播点核对也到此结束。
    mutating func confirm(_ position: Double) {
      confirmed = position
      if !isExtraVersion { held = nil }
    }

    /// 引擎报出片长后核对起播点：只在本次载入第一次采用位置之前、仍在正片标题上时核对，同一份片长只核对一次。
    /// 确认之后片长再变也不重载，不会打断正在看的画面，也不会把进度退回起播时的续播点。
    mutating func startOvershoots(duration: Double) -> Bool {
      guard confirmed == nil, disc == nil, duration > 0, duration != checkedDuration else { return false }
      checkedDuration = duration
      return Self.restarts(from: start, duration: duration, intent: intent)
    }

    /// 起播点越界后从头重载。只在采用位置前发生（见 `startOvershoots`），续播点在条目交给播放器时已经保留
    /// （`holdResumePoint`），重载后采用位置前仍写回它。
    mutating func restartFromBeginning() {
      start = 0
    }

    /// 离开光盘正片标题。没有保留进度时改为保留离开时的正片进度（花絮版本不写回，不保留）。
    mutating func leaveMainTitle(_ mainID: Int, progress: WatchProgress, tracks: PlaybackTrackIndices) {
      guard disc == nil else { return }
      if held == nil, !isExtraVersion { held = progress }
      disc = DiscExcursion(mainID: mainID, tracks: tracks)
    }

    mutating func loadingDiscTitle(asMain: Bool) { disc?.loadedAsMain = asMain }

    mutating func discTracksChanged(_ tracks: PlaybackTrackIndices) { disc?.tracks = tracks }

    /// 引擎已按正片上下文回到正片标题并报出位置。保留进度随后在采用位置时放开。
    mutating func returnedToMainTitle() { disc = nil }

    private static func resumePoint(_ itemID: String, _ position: Double) -> WatchProgress {
      WatchProgress(itemID: itemID, completed: false, positionSeconds: position, durationSeconds: nil, playedAt: Date())
    }
  }
}

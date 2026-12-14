import Combine
import Foundation

/// 首次播放、换集和换版本分别计时。重建管线不会重置本次起播的首帧。
struct PlaybackStartup {
  let requested: ContinuousClock.Instant
  var prepared: ContinuousClock.Instant = .now

  func summary(loaded: ContinuousClock.Instant, firstFrame: ContinuousClock.Instant) -> String {
    func milliseconds(_ time: ContinuousClock.Instant) -> Int64 {
      let elapsed = requested.duration(to: time).components
      return elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    }
    return "[Playback] 起播耗时 准备完成 \(milliseconds(prepared)) ms，载入返回 \(milliseconds(loaded)) ms，首帧 \(milliseconds(firstFrame)) ms"
  }
}

/// 一次全屏播放：持有播放器（`AetherPlayer`），负责起播位置、进度上报和收尾。播放中换集、换版本只替换条目，界面不重新弹出。
/// `stop()` 可重复调用。
@MainActor
final class PlaybackSession: Identifiable {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static let progressInterval: Double = 10
  private static let minimumPlaybackAfterSeek: Double = 10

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
  private var startPosition: Double
  /// 同条目换版时保留上次正片的完整进度，直到新正片确认位置。即使续播点没有越界，
  /// 换用新版片长也可能提前达到已看阈值。独立花絮沿用此快照，不能用花絮的位置解冻。
  private var previousVersionProgress: WatchProgress?
  /// 光盘内的标题共用同一个 Emby 会话。离开正片后直到重新确认正片画面，停止、后台保存和换版
  /// 只使用离开时的正片位置、时长与轨道，不从另一个标题补数据。
  private struct DiscSnapshot {
    let mainID: Int
    let progress: WatchProgress
    var tracks: PlaybackTrackIndices
    /// 当前这次切标题载入是否按正片上下文打开（含续播点、外挂字幕和服务器轨道映射）。
    /// 请求副标题时为 false；若引擎将副标题请求夹取回主标题，须按正片上下文重载后再解冻。
    var loadedAsMain: Bool
  }
  private var frozenMain: DiscSnapshot?
  /// 引擎尚未按正片上下文确认回到主标题前都视为副标题：章节、选轨记忆、上报和自动连播按此隔离。
  /// 回到主标题后，观看记录仍沿用 `frozenMain` 直到正片确认位置，避免写入重载零点。
  var isPlayingSecondaryTitle: Bool {
    guard let frozenMain else { return false }
    return !frozenMain.loadedAsMain || player?.selectedDiscTitleID != frozenMain.mainID
  }

  var isPlayingExtra: Bool { isPlayingSecondaryTitle || prepared.stream.isExtra }
  private var confirmedPosition: Double?
  /// 上次核对起播点用的片长。片长变了要重新核对：换版时引擎在异步载入开始前仍可能报着旧片长。
  private var overshootCheckedDuration: Double?
  private var viewingState: ViewingState = .watching
  /// 当前条目已交给播放器；换条目后等播放界面再次调用 `start()`。
  private var isItemLoaded = false
  private(set) var isStopped = false
  private var lastReportedPause = false
  private var playerObservation: AnyCancellable?
  private var progressTask: Task<Void, Never>?
  /// 开始、进度、停止和观看进度写回都排进协调器的队列，按顺序发送，见 `PlaybackReporter`。
  private let reporter: PlaybackReporter
  private let trackStore: TrackMemoryStore
  private let versionStore: PlaybackVersionStore
  private var currentFile: ServerFileRef { ServerFileRef(server: connection.serverName, itemID: item.id) }
  private var startup: PlaybackStartup?

  var trackKey: TrackMemoryStore.Key? {
    isPlayingSecondaryTitle ? nil : mainTrackIdentity?.key
  }

  private var mainTrackIdentity: TrackMemoryStore.Identity? {
    guard !prepared.stream.isExtra else { return nil }
    return TrackMemoryStore.Identity(
      item: item, server: connection.serverName,
      workTMDBID: episode?.context.tmdbID ?? prepared.workTMDBID)
  }

  init(
    prepared: PreparedPlayback, startPosition: Double, reporter: PlaybackReporter,
    trackStore: TrackMemoryStore, versionStore: PlaybackVersionStore = .init(profile: nil), startup: PlaybackStartup
  ) {
    self.trackStore = trackStore
    self.versionStore = versionStore
    self.startup = startup
    self.prepared = prepared
    if prepared.stream.isExtra {
      previousVersionProgress = WatchProgress(
        itemID: prepared.item.id, completed: false, positionSeconds: startPosition, durationSeconds: nil, playedAt: Date())
      self.startPosition = 0
    } else {
      self.startPosition = startPosition
    }
    self.reporter = reporter
  }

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
  var mediaSources: [ServerMediaSource] { prepared.stream.sources }
  var startSeconds: Double { startPosition }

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

  private var currentSeconds: Double {
    Self.reportedPosition(confirmed: confirmedPosition, startPosition: startPosition)
  }

  /// 首帧前退出时，继续使用起播位置作为观看进度。
  nonisolated static func reportedPosition(confirmed: Double?, startPosition: Double) -> Double {
    let seconds = confirmed ?? startPosition
    return seconds.isFinite ? max(0, seconds) : 0
  }

  /// 起播当前条目：播放界面出现时，以及换条目后各调用一次。
  func start() {
    guard !isStopped, !isItemLoaded else { return }
    let player = makePlayer()
    if playerObservation == nil { observe(player) }
    PlaybackEngineLog.attach(self)
    PlaybackEngineLog.unregister(registeredLogSecrets)
    let payload = prepared.stream.primary.payload
    registeredLogSecrets = PlaybackEngineLog.register(secretsIn: payload)
    player.load(
      payload, startTime: startPosition > 0 ? startPosition : nil,
      selection: trackSelection(forMainTitle: true))
    guard !isStopped else { return }
    itemDidLoad()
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
    if frozenMain == nil {
      // 盘内恢复只用本盘的位置，不能把上一版本的进度当作本盘续播点。
      frozenMain = DiscSnapshot(
        mainID: current, progress: watchProgress(at: currentSeconds),
        tracks: player.reportedTracks, loadedAsMain: false)
      saveProgress()
    }
    let returning = id == frozenMain?.mainID
    loadDiscTitle(id, asMain: returning, on: player)
    return true
  }

  private func loadDiscTitle(_ id: Int, asMain: Bool, on player: AetherPlayer) {
    frozenMain?.loadedAsMain = asMain
    if asMain { viewingState = .watching }
    var payload = prepared.stream.primary.payload
    payload.discTitle = .id(id)
    // Emby 给的外挂、默认流编号和轨道表只对应正片。
    if !asMain { payload.externalSubtitles = [] }
    let resumePosition = frozenMain?.progress.positionSeconds ?? 0
    // 换了标题就是换了一份片长，起播点核对要按新标题重新做一次。
    overshootCheckedDuration = nil
    player.load(
      payload, startTime: asMain && resumePosition > 0 ? resumePosition : nil,
      selection: trackSelection(forMainTitle: asMain))
  }

  /// 请求副标题时若引擎把越界或无效标题夹取回主标题，本次载入没有带正片续播点、外挂字幕和选轨映射；
  /// 按正片上下文重载一次后再解冻进度，避免用 0 秒覆盖已冻结的正片进度。
  @discardableResult
  private func restoreClampedMainTitleIfNeeded() -> Bool {
    guard isItemLoaded, let snapshot = frozenMain, !snapshot.loadedAsMain, let player,
      player.isLoadReturned || player.isPlaybackReady,
      player.selectedDiscTitleID == snapshot.mainID
    else { return false }
    loadDiscTitle(snapshot.mainID, asMain: true, on: player)
    return true
  }

  /// 引擎报出片长、且这次载入已经返回后，片长未知的片源上若起播点已过 90%，按「达到或超过目标已知片长
  /// 则从头播」重载一次。否则退后台或退出时，这段没看过的位置会配上短版的时长被判成看完，写回
  /// `Played = true` 并清掉续播点。
  /// 只核对片长未知的片源：已知片长时首次起播的续播点已由 `resumePosition` 按 90% 过滤，换版时
  /// `replaceItem` 的 `exceedsDuration` 已把超出目标片长的位置归零，这里再判一次会把正常换版拉回开头。
  /// 阈值只用 90%，不带片尾标记：从片尾标记之后续播是既有行为，不能在这里被拉回开头。
  /// 同一份片长只核对一次；起播时就冻结了续播点，所以核对前后立即退后台都不会写错。
  @discardableResult
  private func correctStartOvershootIfNeeded() -> Bool {
    guard !isStopped, isItemLoaded, let player, player.duration > 0,
      (prepared.stream.source.runtimeSeconds ?? 0) <= 0,
      player.isLoadReturned || player.isPlaybackReady,
      player.duration != overshootCheckedDuration
    else { return false }
    overshootCheckedDuration = player.duration
    guard frozenMain == nil, startPosition > 0,
      PlaybackResumePolicy.isCompleted(positionSeconds: startPosition, durationSeconds: player.duration)
    else { return false }
    Logger.info("[Playback] 起播位置超出实际片长，从头播放")
    freezeResumePointIfNeeded()
    startPosition = 0
    confirmedPosition = nil
    viewingState = .watching
    lastReportedPause = false
    player.load(prepared.stream.primary.payload, startTime: nil, selection: trackSelection(forMainTitle: true))
    return true
  }

  /// 当前条目已交给播放器：上报开始，之后的暂停、进度和停止也要上报。
  private func itemDidLoad() {
    isItemLoaded = true
    freezeResumePointIfNeeded()
    report(.start, isPaused: false, position: startPosition)
  }

  /// 本次载入确认首个位置之前，退出和退后台都写回起播时的续播点：同一版本正常续播和换版到更短的片源，
  /// 都不能拿当前版本的时长去判「看完」。引擎读到片长、更新回调还在主队列时退后台的窗口也由它兜住。
  private func freezeResumePointIfNeeded() {
    guard startPosition > 0, previousVersionProgress == nil else { return }
    previousVersionProgress = WatchProgress(
      itemID: prepared.item.id, completed: false, positionSeconds: startPosition, durationSeconds: nil,
      playedAt: Date())
  }

  /// 测试用：不启动播放器，直接进入条目已交给播放器之后的上报流程。
  func itemDidLoadForTesting() { itemDidLoad() }

  /// 换成另一集或另一个版本：当前条目照常上报停止并保存进度，新条目等播放界面调用 `start()` 后起播。
  /// 电视保持当前显示模式；播放器交给下一次载入原位替换，旧画面保留到新条目就绪，不出现黑帧。
  func replaceItem(with next: PreparedPlayback, startPosition: Double, startup: PlaybackStartup) {
    guard !isStopped else { return }
    let sameItem = next.item.id == item.id && next.connection.serverName == connection.serverName
      && next.connection.userID == userID
    let saved = sameItem ? (previousVersionProgress ?? frozenMain?.progress) : nil
    let endedProgress = endCurrentItem()
    frozenMain = nil
    player?.handOverForItemReplacement()
    loggedEngineMessages = 0
    self.startup = startup
    prepared = next
    previousVersionProgress = sameItem ? (saved ?? endedProgress) : nil
    let position = saved?.positionSeconds ?? startPosition
    // 普通版本之间沿用播放位置；切到更短的剪辑时不能用超出片长的位置起播和写回。
    let exceedsDuration = next.stream.source.runtimeSeconds.map { $0 > 0 && position >= $0 } ?? false
    self.startPosition = isPlayingExtra || exceedsDuration ? 0 : position
    confirmedPosition = nil
    // 换版后按新版本的片长重新核对一次起播点。
    overshootCheckedDuration = nil
    viewingState = .watching
    lastReportedPause = false
  }

  func stop() {
    guard !isStopped else { return }
    isStopped = true
    endCurrentItem()
    playerObservation = nil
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
    guard isItemLoaded else { return nil }
    isItemLoaded = false
    guard !prepared.stream.isExtra else { return nil }
    let position = frozenMain?.progress.positionSeconds ?? currentSeconds
    // 停止上报带当前版本的位置，条目观看记录沿用已确认的正片进度。
    let progress = previousVersionProgress ?? watchProgress(at: position)
    let ending = EndedItem(
      stream: prepared.stream, positionSeconds: position, progress: progress,
      tracks: frozenMain?.tracks ?? player?.reportedTracks ?? .init())
    let connection = prepared.connection
    reporter.enqueue(.finish, for: reportedItem) { await Self.finishItem(ending, connection: connection) }
    return progress
  }

  /// 不结束播放，只写回当前条目的观看进度（App 离开前台时）。
  func saveProgress() {
    guard !isStopped, isItemLoaded, !prepared.stream.isExtra else { return }
    // 排在已发起的开始和切轨上报之后。后台可能直接被回收，不能等到 stop 才恢复续播点。
    let progress = previousVersionProgress ?? watchProgress(at: currentSeconds)
    let connection = prepared.connection
    reporter.enqueue(.saveProgress, for: reportedItem) {
      await Self.saveWatchProgress(progress, connection: connection)
    }
  }

  private var reportedItem: PlaybackReporter.Item {
    PlaybackReporter.Item(
      server: prepared.connection.reportingServer, userID: prepared.connection.userID, itemID: prepared.item.id)
  }

  /// 停在 `position` 时要写回的观看进度（测试也直接调用：测试里播放器不会真的播到这个位置）。
  func watchProgress(at position: Double) -> WatchProgress {
    if let frozenMain { return frozenMain.progress }
    let duration = prepared.durationSeconds(playerSeconds: player?.duration)
    let completion = completionSeconds(duration: duration)
    // 从服务端记录的片尾位置续播时，按通常的 90% 判定，避免一打开就清掉续播点。
    let hasReachedCredits = completion.map { startPosition < $0 && position >= $0 } ?? false
    return WatchProgress(
      itemID: prepared.item.id,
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
    if confirmedPosition == nil, case .manual(let id) = prepared.stream.versionPreference,
      id == mediaSource.id, !isPlayingExtra {
      versionStore.remember(id, for: currentFile)
    }
    confirmedPosition = position
    if !prepared.stream.isExtra { previousVersionProgress = nil }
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
        if self.isItemLoaded, self.frozenMain == nil, self.player?.status == .playing {
          self.report(.progress(.timeUpdate), isPaused: false, position: self.currentSeconds)
        }
      }
    }
  }

  /// 处理播放器事件（测试也直接调用它模拟播放器）。`generation` 是事件所属的那次载入（`AetherPlayer.generation`）：
  /// 换条目后才处理到的上一条目的失败或暂停不能算到新条目头上，直接丢弃。
  func handle(_ event: AetherPlayer.Event, generation: UInt64) {
    guard !isStopped, generation == player?.generation else { return }
    switch event {
    case .failed(let failure):
      var keepsRememberedVersion = false
      if isItemLoaded, confirmedPosition == nil, player?.firstFrameAt == nil, !isPlayingExtra,
        case .remembered(let id) = prepared.stream.versionPreference, id == mediaSource.id
      {
        if PlaybackFailureMessage.shouldForgetRememberedVersion(for: failure) {
          versionStore.forget(id, for: currentFile)
        } else {
          keepsRememberedVersion = true
        }
      }
      Logger.error(
        "[Playback] 播放失败: \(failure.kind ?? "unknown") \(failure.underlyingDomain ?? "") "
          + "\(failure.underlyingCode.map(String.init) ?? "") \(PlaybackLog.redacted(failure.message))")
      let message = PlaybackFailureMessage.message(
        for: failure, source: mediaSource, beforeFirstFrame: player?.firstFrameAt == nil)
      onFailure?(keepsRememberedVersion ? PlaybackFailureMessage.withRememberedVersionHint(message) : message)
    case .statusChanged(.paused):
      handlePauseChange(isPaused: true)
    case .statusChanged(.playing):
      handlePauseChange(isPaused: false)
    case .seekStarted:
      if isItemLoaded, !isPlayingSecondaryTitle { viewingState = .afterSeek(firstPlayingPosition: nil) }
    case .positionConfirmed(let position, let isPlaying):
      guard isItemLoaded else { return }
      if correctStartOvershootIfNeeded() { return }
      if frozenMain != nil {
        if restoreClampedMainTitleIfNeeded() { return }
        guard !isPlayingSecondaryTitle else { return }
        frozenMain = nil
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
      if var snapshot = frozenMain {
        snapshot.tracks = player?.reportedTracks ?? .init()
        frozenMain = snapshot
      }
      let progress: PlaybackReportEvent.Progress = switch choice {
      case .audio: .audioTrackChange
      case .subtitle: .subtitleTrackChange
      case nil: .timeUpdate
      }
      report(
        .progress(progress), isPaused: player?.status == .paused,
        position: frozenMain?.progress.positionSeconds ?? currentSeconds, kind: .tracks)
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
    guard isItemLoaded, frozenMain == nil, isPaused != lastReportedPause else { return }
    lastReportedPause = isPaused
    report(.progress(isPaused ? .pause : .unpause), isPaused: isPaused, position: currentSeconds)
  }

  // MARK: - 上报（排进 `PlaybackReporter` 按顺序发送，调用方不等结果，失败只记日志）

  private func report(
    _ event: PlaybackReportEvent, isPaused: Bool, position: Double, kind: PlaybackReporter.Kind = .progress
  ) {
    // Emby 的观看记录属于条目。花絮连开始、停止也不发，避免服务器自行更新正片进度。
    guard !isPlayingExtra else { return }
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
      Logger.warning("[Playback] 播放状态上报失败: \(error.localizedDescription)")
    }
  }

  /// 停止播放的条目：停止上报用的流和位置，以及要写回的观看进度。
  struct EndedItem {
    let stream: PreparedStream
    let positionSeconds: Double
    let progress: WatchProgress
    var tracks = PlaybackTrackIndices()
  }

  /// 先上报停止，再写回观看进度；按顺序发，写回不会被停止上报刚更新的数据盖掉。
  static func finishItem(_ ending: EndedItem, connection: any MediaServerConnection) async {
    await send(
      .stopped, for: ending.stream, positionSeconds: ending.positionSeconds, isPaused: true,
      tracks: ending.tracks, connection: connection)
    await saveWatchProgress(ending.progress, connection: connection)
  }

  static func saveWatchProgress(_ progress: WatchProgress, connection: any MediaServerConnection) async {
    do {
      try await connection.saveWatchProgress(progress)
    } catch {
      Logger.warning("[Playback] 保存观看进度失败: \(error.localizedDescription)")
    }
  }
}

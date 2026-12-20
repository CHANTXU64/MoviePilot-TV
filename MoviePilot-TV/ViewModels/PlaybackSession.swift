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
    let progress: WatchProgress?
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
    let progress: MainProgressGuard
    let viewing: ViewingState
    let interruption: Interruption
    let sameSource: Bool
  }
  private var restart: Restart?
  var interruptedPlayback: PreparedPlayback { restart?.original ?? prepared }
  /// 换集、换版、切段和中断恢复共用一个在途请求。取代与退出都先取消原请求。
  var switchTask: Task<Void, Never>?
  /// 播放器内的换版和分段读取提示。
  var onNotice: ((String) -> Void)?
  /// 首帧前自动换上的版本已就绪，播放界面要重新准备并起播。手动换版仍走原来的 completion。
  var onAutomaticItemReplaced: (() -> Void)?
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
    Logger.warning("[Playback] ffmpeg \(PlaybackLog.redacted(text))")
    if loggedEngineMessages == Self.engineLogLimit {
      Logger.warning("[Playback] FFmpeg 在这个条目上已经记了 \(Self.engineLogLimit) 条警告和错误，后面的不再记")
    }
  }

  static let engineLogLimit = 50

  private var currentSeconds: Double { mainProgress.position }

  private var recoveryPosition: Double {
    if isPlayingSecondaryTitle, let player {
      // 光盘重开时引擎先把时钟清零，副标题第一次确认位置前沿用请求的落点。
      let time = mainProgress.disc?.secondaryPosition ?? player.loadedStartTime ?? player.position
      return time.isFinite ? max(0, time) : 0
    }
    if case .afterSeek(_, let latest?) = viewingState { return latest }
    return currentSeconds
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
    PlaybackEngineLog.unregister(registeredLogSecrets)
    var payload = prepared.stream.primary.payload
    let secondary = mainProgress.disc?.loadedAsMain == false
    if secondary { payload.externalSubtitles = [] }
    registeredLogSecrets = PlaybackEngineLog.register(secretsIn: payload)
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

  /// 起点依赖上次的片长、片源片长缺失、跨段跳转或同源重试时，以本次实测片长核对落点。
  @discardableResult
  private func correctStartOvershootIfNeeded() -> Bool {
    guard !isStopped, isItemLoaded, let player,
      mainProgress.needsMeasuredDuration || (!prepared.isAdditionalPart && prepared.pendingFirstPartDuration != nil)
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

  /// 当前条目已交给播放器：上报开始，之后的暂停、进度和停止也要上报。
  private func itemDidLoad(isPaused: Bool = false) {
    isItemLoaded = true
    // 接段从头播，确认观看前仍保留目标段的旧位置（包括不足续播门槛的位置）。
    if let index = prepared.currentPartIndex, !item.parts[index].completed {
      mainProgress.holdResumePoint(item.parts[index].position)
    } else {
      mainProgress.holdResumePoint()
    }
    lastReportedPause = isPaused
    report(.start, isPaused: isPaused, position: mainProgress.start)
  }

  /// 测试用：不启动播放器，直接进入条目已交给播放器之后的上报流程。
  func itemDidLoadForTesting() { itemDidLoad() }

  /// 所有切换都在准备成功后交接一次。冻结旧文件进度的同时确定新文件的续播和失败策略。
  func replaceItem(with next: PreparedPlayback, transition: PlaybackTransition, startup: PlaybackStartup) {
    guard !isStopped else { return }
    let sameFile = !next.isAdditionalPart && !prepared.isAdditionalPart && next.item.id == item.id
      && next.connection.serverName == connection.serverName && next.connection.userID == userID
    if isItemLoaded, player?.firstFrameAt != nil { mainProgress.didShowFrame() }
    let ended = endCurrentItem() ?? interruption?.progress
    var next = next
    switch transition {
    case .part, .restart(sameSource: true):
      if case .part = transition, let ended { next.item.record(ended) }
      next.retainPartDurations(from: prepared, measured: isPlayingSecondaryTitle ? nil : player?.settledDuration)
    default:
      break
    }
    let progress = mainProgress.replacing(
      with: next, transition: transition, sameFile: sameFile, ended: ended, leaving: prepared.version,
      interruptedAt: interruption?.position)
    if case .restart(let sameSource) = transition, let interruption {
      restart = Restart(
        original: prepared, progress: mainProgress, viewing: viewingState,
        interruption: interruption, sameSource: sameSource)
    } else {
      restart = nil
    }
    interruption = nil
    player?.handOverForItemReplacement()
    loggedEngineMessages = 0
    self.startup = startup
    prepared = next
    mainProgress = progress
    if restart?.sameSource == true, case .afterSeek = viewingState {
      viewingState = .afterSeek()
    } else {
      viewingState = progress.isPartSeek ? .afterSeek() : .watching
    }
    lastReportedPause = false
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
    prepared = restart.original
    mainProgress = restart.progress
    viewingState = restart.viewing
    interruption = restart.interruption
    self.restart = nil
    startup = nil
  }

  func stop() {
    guard !isStopped else { return }
    isStopped = true
    cancelSwitch()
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
    onInterruption = nil
    interruption = nil
    restart = nil
    onNotice = nil
    onAutomaticItemReplaced = nil
  }

  /// 失败版本仍需结束服务器上的播放会话。后台保存和停止共用同一个写回判断。
  private var progressToSave: WatchProgress? {
    guard mainProgress.canWriteProgress else { return nil }
    let progress = watchProgress(at: currentSeconds)
    // 切版时保留的位置可以来自另一份首段文件，不能借本次流的会话写回。
    return progress.itemID == prepared.stream.item.id ? progress : nil
  }

  @discardableResult
  private func endCurrentItem() -> WatchProgress? {
    partLoad?.cancel()
    partLoad = nil
    guard isItemLoaded else { return nil }
    isItemLoaded = false
    guard !mainProgress.isExtraVersion else { return nil }
    let progress = progressToSave
    let ending = PlaybackEnd(
      stream: prepared.stream, positionSeconds: currentSeconds, progress: progress,
      tracks: mainProgress.disc?.tracks ?? player?.reportedTracks ?? .init())
    let caps = ending.stream.capabilities
    if caps.contains(.reportsSession) || (progress != nil && caps.contains(.writesProgress)) {
      reporter.enqueue(.finish, for: reportedItem, update: .init(progress, for: prepared)) { [connection] in
        await connection.finish(ending)
      }
    }
    return progress
  }

  /// App 离开前台，排在本次开始和切轨上报之后。
  func saveProgress() {
    guard !isStopped, isItemLoaded, scope.canContinue,
      prepared.stream.capabilities.contains(.writesProgress), let progress = progressToSave
    else { return }
    let stream = prepared.stream
    let connection = prepared.connection
    reporter.enqueue(.saveProgress, for: reportedItem, update: .init(progress, for: prepared)) {
      await connection.saveProgress(stream, progress: progress)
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
    let hasReachedCredits = completion.map { mainProgress.viewingStart < $0 && position >= $0 } ?? false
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
    if case .afterSeek(let firstPlayingPosition, _) = viewingState {
      // 跳转后连续播满一小段才采用新位置，落在片尾里也一样：跳到片尾看几秒就退出、拖到最后几秒直接播完，
      // 都保留跳转前的进度；跳过尾声后接着看下去（含看完片尾）照常算看完。
      let first = isPlaying ? min(firstPlayingPosition ?? position, position) : firstPlayingPosition
      guard isPlaying, let first, position - first >= Self.minimumPlaybackAfterSeek else {
        viewingState = .afterSeek(firstPlayingPosition: first, latestPosition: position)
        return
      }
      viewingState = .watching
    }
    // 沿用当前载入代际的首个正片位置确认。请求受理、轨道就绪、首帧前退出都不产生版本记忆。
    if mainProgress.confirmed == nil, case .manual(let id) = prepared.version.preference,
      id == prepared.versionSource.id, !isPlayingExtra {
      versionStore.remember(
        id, for: currentFile, series: item.kind == .episode ? mainTrackIdentity : nil, in: mediaSources)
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
    guard !isStopped, scope.canContinue, !mainProgress.hasFailed, generation == player?.generation else { return }
    switch event {
    case .failed(let failure):
      Logger.error(
        "[Playback] 版本 \(mediaSource.id) 播放失败: \(failure.kind ?? "unknown") \(failure.underlyingDomain ?? "") "
          + "\(failure.underlyingCode.map(String.init) ?? "") \(PlaybackLog.redacted(failure.message))")
      let policy = PlaybackFailureMessage.firstFrameRecovery(for: failure)
      // 音轨属于当前文件，任一段都可原位恢复。换版本的资格仍由起播状态决定。
      if isItemLoaded, policy == .retryAudio, retryAudioAfterNoOutput() { return }
      if player?.firstFrameAt != nil {
        mainProgress.didShowFrame()
        restart = nil
      }
      let beforeFirstFrame = mainProgress.isStarting
      let message = PlaybackFailureMessage.message(
        for: failure, source: mediaSource, beforeFirstFrame: beforeFirstFrame)
      // 首帧前恢复失败只更新面板原因。后续段的文件名和时钟都可能与所选版本不同。
      if restart != nil {
        cancelRestart()
        onInterruption?(.restartFailed(message))
        return
      }
      let canRestart = isItemLoaded && (!beforeFirstFrame || mainProgress.isRestarting)
      var recovery = isItemLoaded ? mainProgress.fail() : nil
      // 菜单切到花絮失败仍可回切原版本。没有可回切目标时，不把正片当作花絮的替代品。
      if case .next = recovery {
        if !isPlayingExtra { forgetRememberedVersionIfNeeded(failure) }
        if isPlayingExtra || policy != .switchVersion { recovery = nil }
      }
      if canRestart {
        // 文件已经失效，立即结束它的服务器会话。等待用户选择期间不再上报或重复写回。
        let position = recoveryPosition
        let tracks = player?.restartSettings
        let progress = endCurrentItem() ?? mainProgress.held
        interruption = Interruption(message: message, position: position, progress: progress, tracks: tracks)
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
      if mainProgress.isAwayFromMainTitle {
        if restoreClampedMainTitleIfNeeded() { return }
        if isPlayingSecondaryTitle {
          mainProgress.confirmSecondaryPosition(position)
          return
        }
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
      if player?.firstFrameAt != nil {
        mainProgress.didShowFrame()
        restart = nil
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

  private func handlePauseChange(isPaused: Bool) {
    guard isItemLoaded, !mainProgress.isAwayFromMainTitle, isPaused != lastReportedPause else { return }
    lastReportedPause = isPaused
    report(.progress(isPaused ? .pause : .unpause), isPaused: isPaused, position: currentSeconds)
  }

  // MARK: - 首帧前自动换版与换音轨

  /// 可以自动换上的版本：明确标为花絮的和短片长被判成花絮的都不算，菜单里仍可手选。
  /// 只有片源确定不在了或 FFmpeg 认不出数据才遗忘；其它失败保留记忆，下次仍先试它。
  private func forgetRememberedVersionIfNeeded(_ failure: PlaybackFailure) {
    guard PlaybackFailureMessage.rememberedVersionAction(for: failure) == .forget,
      case .remembered(let id) = versionStore.preference(for: currentFile),
      id == prepared.versionSource.id, mediaSources.filter({ $0.id == id }).count == 1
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
    _ event: PlaybackReportEvent, isPaused: Bool, position: Double, kind: PlaybackReporter.Kind = .progress
  ) {
    // Emby 的观看记录属于条目。花絮连开始、停止也不发，避免服务器自行更新正片进度。
    guard mainProgress.canReport(event, selected: player?.selectedDiscTitleID),
      prepared.stream.capabilities.contains(.reportsSession) else { return }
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
    /// 每次重试沿用同一份起播意图，保留按片长裁剪前的位置。只有续播使用 60 秒和 90% 门槛。
    enum StartIntent {
      case resume(saved: Double, requiresConfirmation: Bool = false)
      case carryOver(requested: Double)
      case partSeek(target: Double)

      func position(for duration: Double?) -> Double {
        switch self {
        case .resume(let saved, _):
          return PlaybackResumePolicy.resumePosition(positionSeconds: saved, durationSeconds: duration) ?? 0
        case .carryOver(let requested), .partSeek(let requested):
          if let duration, restarts(from: requested, duration: duration) { return 0 }
          return requested
        }
      }

      /// 引擎晚到的片长也要按发起这次播放的意图核对。
      func restarts(from position: Double, duration: Double) -> Bool {
        guard position > 0, duration > 0 else { return false }
        switch self {
        case .resume: return PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration)
        case .carryOver, .partSeek: return position >= duration
        }
      }
    }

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
      case starting(PlaybackSwitch.Recovery?)
      case restarting
      case playing
      case failedBeforeFrame(PlaybackSwitch.Recovery?)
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

    var canWriteProgress: Bool {
      if case .failedBeforeFrame = phase { return false }
      if case .failedAfterFrame = phase, held == nil, position == 0 { return false }
      guard !isRestarting, !isExtraVersion else { return false }
      switch intent {
      case .partSeek, .resume(_, true): return confirmed != nil
      case .carryOver, .resume: return true
      }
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
        return action
      case .restarting:
        phase = .failedBeforeFrame(nil)
        return nil
      case .playing:
        phase = .failedAfterFrame
        return nil
      case .failedBeforeFrame, .failedAfterFrame:
        return nil
      }
    }

    /// 连续手选时，只有已出画的版本才接替原来的回切目标。
    private func rollbackTarget(leaving source: ServerMediaSource) -> PlaybackSwitch.Recovery? {
      switch phase {
      case .playing:
        return .previous(sourceID: source.id, name: source.name, position: retainedMainPosition ?? position)
      case .starting(let action), .failedBeforeFrame(let action):
        if case .previous = action { return action }
        return nil
      case .restarting, .failedAfterFrame:
        return nil
      }
    }

    let itemID: String
    /// 当前片源明确标为花絮：不写回观看记录，也不放开保留进度。
    let isExtraVersion: Bool
    private let intent: StartIntent
    /// 本次载入的起播点。
    private(set) var start: Double
    /// 同源重试只重开文件，是否从片尾之前看过来仍按本次观看的原始起点判断。
    private var startBeforeInterruption: Double?
    var viewingStart: Double { startBeforeInterruption ?? start }
    var needsMeasuredDuration: Bool { isPartSeek || startBeforeInterruption != nil }
    /// 本次载入最近采用的正片位置。
    private(set) var confirmed: Double?
    /// 保护期间写回的条目观看进度，只放正片的进度。
    private(set) var held: WatchProgress?
    private(set) var disc: DiscExcursion?
    /// 起播点上次按哪个片长核对过。
    private var checkedDuration: Double?

    private init(
      _ playback: PreparedPlayback, intent: StartIntent, start: Double? = nil, held: WatchProgress?,
      attempted: Set<String>? = nil
    ) {
      let resuming = switch intent {
      case .resume: true
      case .carryOver, .partSeek: false
      }
      phase = .starting(playback.isAdditionalPart ? nil : .next(
        attempted: attempted ?? [playback.versionSource.id], resuming: resuming))
      itemID = playback.stream.item.id
      isExtraVersion = playback.isExtraVersion
      self.intent = intent
      self.start = isExtraVersion ? 0 : (start ?? intent.position(for: playback.sourceDuration))
      self.held = held
    }

    /// 首次进入播放器，沿用协调器按条目信息算出的起播点。
    static func firstLoad(_ playback: PreparedPlayback, at position: Double) -> Self {
      Self(playback, intent: .resume(saved: playback.savedPosition), start: position,
        held: playback.isExtraVersion ? resumePoint(playback.stream.item.id, position) : nil)
    }

    /// 换版前尚未确认画面、正在看花絮或光盘副标题时，沿用正片的起播意图。
    /// held 可能只是防止从头播放覆盖服务器的旧进度，不代表要跳到那里。
    private var retainedMainPosition: Double? {
      guard let held else { return nil }
      if let confirmed, !isExtraVersion { return confirmed }
      switch intent {
      case .resume: return held.positionSeconds
      case .carryOver(let requested): return requested
      case .partSeek(let target): return target
      }
    }

    func replacing(
      with next: PreparedPlayback, transition: PlaybackTransition, sameFile: Bool,
      ended: WatchProgress?, leaving version: PlaybackVersion, interruptedAt: Double?
    ) -> Self {
      switch transition {
      case .restart(let sameSource):
        // 同一段直接回到中断点，不套用日常续播的片头和片尾门槛。跨版本的后续段各有自己的时钟。
        let target = interruptedAt ?? position
        var result: Self
        if sameSource {
          // 已播放到的落点可能超过服务器的旧片长。这里只交给引擎，实测片长到达后再核对。
          let nextIntent: StartIntent
          if isExtraVersion || disc != nil {
            nextIntent = intent
          } else if isPartSeek && confirmed == nil {
            nextIntent = .partSeek(target: target)
          } else {
            nextIntent = .carryOver(requested: target)
          }
          result = Self(next, intent: nextIntent, held: held ?? ended)
          result.start = disc == nil ? target : position
          result.startBeforeInterruption = viewingStart
          result.disc = disc
        } else if sameFile {
          result = Self(next, intent: .carryOver(requested: retainedMainPosition ?? target), held: held ?? ended)
        } else {
          result = .firstLoad(next, at: next.resumePosition ?? 0)
        }
        result.phase = .restarting
        return result
      case .part(.automatic):
        return Self(next, intent: .carryOver(requested: 0), held: nil)
      case .resume, .part(.manual):
        return .firstLoad(next, at: next.resumePosition ?? 0)
      case .part(.seek(let position)):
        return Self(next, intent: .partSeek(target: position.seconds), held: nil)
      case .item(let requested):
        let mainPosition = next.isExtraVersion ? position : requested
        let targetPosition = sameFile ? retainedMainPosition ?? mainPosition : requested
        var result = Self(
          next, intent: .carryOver(requested: targetPosition),
          held: sameFile ? (held ?? ended) : nil)
        if sameFile, let target = rollbackTarget(leaving: version.source),
          case .previous(let id, _, _) = target, id != next.versionSource.id
        {
          // 刚离开的版本重号时无法按编号回切，保留手选失败原因，也不再按自动顺序换版。
          result.phase = .starting(version.sources.filter { $0.id == id }.count == 1 ? target : nil)
        }
        return result
      case .retry(let attempted, let resume):
        // 失败前的观看记录只供写回保护。即使本次指定从头播放，也不能把历史进度当成跳转目标。
        var result: Self
        if resume {
          // 独立文件只认自己的续播点。尚未确认位置就退出，也不能用起点 0 覆盖它的记录。
          result = Self(next, intent: .resume(saved: next.savedPosition, requiresConfirmation: true),
            start: next.resumePosition ?? 0, held: nil, attempted: attempted)
        } else {
          result = Self(next, intent: intent, held: itemID == next.stream.item.id ? held : nil, attempted: attempted)
        }
        result.holdResumePoint(next.savedPosition)
        return result
      case .restore(let position):
        var result = Self(next, intent: .carryOver(requested: position), held: held)
        result.phase = .starting(nil)
        return result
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
      didShowFrame()
      confirmed = position
      if !isExtraVersion { held = nil }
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
    mutating func leaveMainTitle(_ mainID: Int, progress: WatchProgress, tracks: PlaybackTrackIndices) {
      guard disc == nil else { return }
      if held == nil, !isExtraVersion { held = progress }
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

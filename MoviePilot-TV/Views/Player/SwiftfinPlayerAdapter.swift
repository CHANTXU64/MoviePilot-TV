import Combine
import SwiftUI
import UIKit

// 把移植自 Swiftfin 的 tvOS 播放界面（Views/Player/Swiftfin）接到 MoviePilot-TV 的播放会话上。
// Swiftfin 界面读写的是它自己的 `MediaSession`（依赖 Jellyfin），这里按同名提供只实现界面用到成员的适配对象，
// 底层是 `PlaybackSession` 与它创建的 `AetherPlayer`；条目、章节等数据类型见 SwiftfinPlayerModels.swift。

/// 从播放请求被接受到结束都由同一个全屏界面呈现。会话准备好后在转圈下方挂载视频。
struct InAppPlaybackScreen: View {
  @ObservedObject var coordinator: PlaybackCoordinator
  let request: PlaybackCoordinator.Presentation
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var readingDisc = false
  @State private var hasAppeared = false
  @State private var mediaSession: MediaSession?
  @FocusState private var isLoadingFocused: Bool

  var body: some View {
    ZStack {
      if let mediaSession, coordinator.session === mediaSession.librarySession {
        VideoPlayer(mediaSession: mediaSession)
          .disabled(mediaSession.isPlayerCovered)
          .accessibilityHidden(mediaSession.isPlayerCovered)
      }
      if coordinator.presentation?.id == request.id,
        coordinator.session == nil || mediaSession?.isWaitingForFirstFrame != false
      {
        PlaybackLoadingScreen(
          showsIndicator: coordinator.failure == nil,
          message: readingDisc ? "正在读取蓝光原盘" : mediaSession?.enginePlayer.startupMessage ?? AetherPlayer.preparingMessage,
          failureMessage: coordinator.resolvingFailureMessage)
          .focusable()
          .focusEffectDisabled()
          .focused($isLoadingFocused)
          .onChange(of: coordinator.failure == nil, initial: true) { _, active in
            isLoadingFocused = active
          }
          .onExitCommand {
            guard coordinator.discPicker.request == nil, coordinator.failure == nil else { return }
            if let mediaSession, coordinator.session === mediaSession.librarySession {
              mediaSession.stop()
            } else {
              coordinator.dismissPresentation(request)
            }
          }
      }
    }
    .onReceive(coordinator.discPicker.$reading.removeDuplicates()) { readingDisc = $0 }
    .overlay(alignment: .bottom) {
      if readingDisc, mediaSession?.isWaitingForFirstFrame == false, coordinator.discPicker.request == nil {
        Text("正在读取蓝光原盘").padding().background(.black.opacity(0.7), in: Capsule()).padding(.bottom, 90)
          .allowsHitTesting(false)
      }
    }
    // 只在首次进全屏时淡入，解析和挂载播放器不等动画结束。
    .opacity(hasAppeared || reduceMotion ? 1 : 0)
    .onAppear {
      withAnimation(.easeInOut(duration: 0.35)) { hasAppeared = true }
    }
    .modifier(PlaybackPrompts(coordinator: coordinator, request: request))
    .onChange(of: mediaSession?.isWaitingForFirstFrame) { _, waiting in
      if waiting == false, mediaSession?.interruptionMessage == nil {
        request.log("首帧就绪，撤下加载界面")
      }
    }
    .onDisappear { request.log("全屏界面退出") }
    .onChange(of: coordinator.session?.id, initial: true) {
      guard coordinator.presentation?.id == request.id else { return }
      guard let session = coordinator.session else {
        mediaSession = nil
        return
      }
      let coordinator = coordinator
      mediaSession = MediaSession(
        session: session,
        onExit: { coordinator.endSession(session, notice: $0) },
        onSwitchItem: { coordinator.switchItem($0, in: session, completion: $1) })
    }
    // 和 App 里其他面板一样用 Sheet，底下停着的播放器由系统压暗。返回键关闭 Sheet 就是退出播放；
    // 重试成功时会话清掉中断，Sheet 随之收起，不经过这里的 set。
    .sheet(isPresented: Binding(
      get: { mediaSession?.interruptionMessage != nil },
      set: { presented in
        guard !presented, let mediaSession, mediaSession.interruptionMessage != nil else { return }
        if let picker = coordinator.discPicker.request, picker.host == .interruption {
          coordinator.discPicker.finish(picker.id, cancelled: true)
          return
        }
        mediaSession.stop()
      }
    )) {
      if let mediaSession, let session = mediaSession.librarySession {
        PlaybackInterruptionView(mediaSession: mediaSession, session: session)
          .modifier(DiscPickerHost(picker: coordinator.discPicker, host: .interruption))
      }
    }
    // 试看到一半连按两下播放键打开。面板开着时暂停，关掉后接着播。
    .sheet(item: Binding(
      get: { mediaSession?.trialReminder.editing },
      set: { if $0 == nil { mediaSession?.trialReminder.endEditing() } }
    )) { offer in
      if let api = mediaSession?.librarySession?.scope.apiService {
        SubscribeSheet(apiService: api, subscribe: offer.draft, isNewSubscription: true)
      }
    }
  }
}

/// 播放器设置项的固定取值；平台能力的差异在使用处说明。
enum VideoPlayerDefaults {
  /// 遥控器左右键点一下跳多远，与系统播放器相同。
  static let jumpInterval: Duration = .seconds(10)
  /// 左右键按住多久算长按，开始快退、快进。
  static let scanHoldDelay: Duration = .milliseconds(500)
  /// 控制条显示多久后自动收起；只显示进度条（跳转、轻触触控板）时更短。
  static let controlsAutoHideInterval: TimeInterval = 5
  static let progressAutoHideInterval: TimeInterval = 2
  /// 控制条、进度条收起时的淡出时长。
  static let controlsFadeDuration: TimeInterval = 0.25
  /// 自动收起后的第一次返回只消费、不退出播放：覆盖人从看见进度条到按下返回键的反应与动作时间。
  /// 从进度条淡出结束开始算，实际保护期还要加上 `controlsFadeDuration`。
  static let menuExitGuard: Duration = .seconds(1)
  /// 同一次物理按键可能经手势和 `pressesEnded` 各到一次；这段时间内的重复回调按同一次按键处理。
  /// 同一次按下的回调在同一轮事件里，相隔几毫秒；80ms 也低于人有意的连按间隔。
  static let menuDuplicateWindow: Duration = .milliseconds(80)
  /// 播中缓冲自动露出进度条与慢跳转显示加载转圈前的延迟，避免短暂抖动或本地短跳转闪烁。
  static let activityIndicatorDelay: Duration = .milliseconds(500)
  static let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
  /// 控制条收起后再按 Menu 是否先确认再退出。
  static let confirmClose = false
  static let supplements: [VideoPlayerSupplementType] = VideoPlayerSupplementType.supportedCases
  /// 工具栏按钮：字幕、音轨和版本看片中途常换，和系统播放器的字幕、音频一样直接放工具栏，不进「…」菜单。
  static let barActionButtons: [VideoPlayerActionButton] = [.playPreviousItem, .playNextItem, .subtitles, .audio, .versions]
  static let menuActionButtons: [VideoPlayerActionButton] = [
    .videoScale, .audioOffset, .subtitleOffset, .playbackSpeed, .pictureInPicture, .parts,
  ].filter { VideoPlayerActionButton.supportedCases.contains($0) }
}

// MARK: - 播放器能力（与 Swiftfin 同名的协议）

@MainActor
protocol MediaPlayer: AnyObject {
  var displayTitle: String { get }
  var supportedRates: ClosedRange<Double> { get }
}

@MainActor
protocol VideoMediaPlayer: MediaPlayer {
  var videoState: VideoPlaybackState { get }
}

/// 支持音频、字幕偏移。
@MainActor
protocol MediaPlayerOffsetProviding {}

/// 支持画中画。MoviePilot-TV 的 tvOS 播放不提供，没有类型遵循它（tvOS 上 Swiftfin 也去掉了画中画按钮）。
@MainActor
protocol MediaPlayerPictureInPictureProviding {
  var isPiPActive: Bool { get }
  var isPiPTransitioning: Bool { get }
}

struct VideoPlaybackState: Equatable {
  var videoSize: CGSize = .zero
}

/// `MediaSession.player` 指向的播放器描述。
@MainActor
final class AetherPlayerAdapter: VideoMediaPlayer, MediaPlayerOffsetProviding {
  nonisolated deinit {}

  private let player: AetherPlayer

  init(player: AetherPlayer) {
    self.player = player
  }

  let displayTitle = "AetherEngine"
  var supportedRates: ClosedRange<Double> { player.supportedRates }

  var videoState: VideoPlaybackState {
    VideoPlaybackState(videoSize: player.videoSize)
  }
}

// MARK: - MediaSession

/// 播放界面读到的会话状态。播放位置、就绪、缓冲由播放器的位置和事件写入，值不变时不发布，
/// 与 Swiftfin `MPVMediaPlayer.updateTiming` 相同：播放位置每秒刷新多次，界面若直接跟着它，
/// 整个控制层（含菜单）会跟着反复重建。
/// 跳转在这里合并连续请求，界面立即显示目标位置，播放器完成后再回到真实位置。
@MainActor
@Observable
final class MediaSession {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 换集、换版本：交给 `PlaybackCoordinator.switchItem`。按集播放时带上 MoviePilot 集列表里的那一集和它所在那一季的列表。
  typealias SwitchItem = (
    _ request: PlaybackSwitch, _ completion: @escaping (PlaybackCoordinator.SwitchResult) -> Void
  ) -> Void

  /// 退出播放，交给 `PlaybackCoordinator.endSession`。`notice` 是要告诉用户的说明（比如下一集在另一台服务器上）。
  typealias Exit = (_ notice: String?) -> Void

  enum State {
    case initial
    case loadingItem
    case preparing
    case playback
    case error
    case stopped
  }

  enum PlaybackRequestStatus {
    case playing
    case paused
  }

  enum Activity: Equatable {
    case loading
    case buffering
    case seeking
    case switchingDisplay
  }

  struct PlaybackState: Equatable {
    var isReady = false
    var isSeekable = false
    var isSeeking = false
    var isBuffering = false
    var sourceStall: AetherPlayer.SourceStall?
    // 只保留工具栏的两个位置。菜单内容、选轨和上报始终用当前文件的轨道。
    var showsAudioButton = false
    var showsSubtitleButton = false
    /// 缓冲已走到恢复阈值的百分比（0…1）；引擎量不出目标的路径为 nil。
    var rebufferFraction: Double?
    var duration: Duration?
  }

  /// 与 Swiftfin `mediaSession.logger` 相同的调用方式，写入工程日志。
  struct SessionLogger {
    func debug(_ message: String) { Logger.debug("[Playback] \(PlaybackLog.redacted(message))") }
    func error(_ message: String) { Logger.error("[Playback] \(PlaybackLog.redacted(message))") }
  }

  let enginePlayer: AetherPlayer
  let logger = SessionLogger()
  // 试看只有外部管理的引擎，没有媒体库会话、队列或上报目标。
  let librarySession: PlaybackSession?
  let trial: TrialPlayback?
  private(set) var playbackItem: MediaPlayerItem?
  let userSession: UserSession
  private(set) var queue: (any MediaPlayerQueue)?
  private(set) var playbackRequestStatus: PlaybackRequestStatus = .playing {
    didSet {
      if playbackRequestStatus == .paused { segments.cancelAutomaticSkip() }
    }
  }
  var commandError: String?

  var rate: Double {
    get { enginePlayer.requestedRate }
    set { if trial == nil { enginePlayer.setRate(newValue) } }
  }

  /// 就绪、可跳转、缓冲与时长，值变化时才更新。
  private(set) var playbackState = PlaybackState()
  /// 播放器读到的当前条目内嵌章节，随播放器更新；播放器还不知道时为 nil。
  private var embeddedChapters: [ServerChapter]?
  /// 播放器报告的播放位置，变化满 `positionPublishStep` 才更新（见 `publishPosition`）。只有进度条和时间读它。
  private var observedPosition: Duration = .zero
  /// 界面显示的跳转目标；播放器完成跳转后清空。
  private enum SeekTarget: Equatable {
    case local(Duration, discChapterID: Int?, skippingIntro: Bool)
    case part(id: String, start: PlaybackSwitch.PartStart, elapsed: Duration)
  }
  private var pendingSeek: SeekTarget?
  private(set) var isStopped = false
  /// 播放界面出现后才起播。
  private var hasStarted = false
  /// 正在为换集、换版本解析新条目。
  private var isSwitchingItem = false

  enum InterruptionAction: Equatable {
    case retry
    case version(String)
    case openLibrary
  }

  private(set) var interruptionAction: InterruptionAction?
  private(set) var interruptionMessage: String?
  private(set) var interruptedItem: MediaPlayerItem?
  /// 中断面板收起期间播放条目可能已经替换，显示时间沿用发生中断时的累计时间轴。
  private(set) var interruptionElapsed: Duration = .zero
  /// 只在首次起播时盖住播放界面。揭开后换集、换版本保留当前画面和控制条。
  private(set) var isWaitingForFirstFrame = true
  var isPresentingPlaybackSheet: Bool {
    interruptionMessage != nil || trialReminder.editing != nil || choosingDisc
  }

  /// 起播遮挡或面板盖在播放器上时，底层不接焦点、按键和无障碍，提示也等揭开后再出。
  var isPlayerCovered: Bool {
    isWaitingForFirstFrame || isPresentingPlaybackSheet
  }
  /// 当前文件的提示。起播遮挡揭开前，换版和分段提示可能先后到达。
  private(set) var playbackNotice: String?

  @ObservationIgnored private let playerAdapter: AetherPlayerAdapter
  @ObservationIgnored private let onExit: Exit
  @ObservationIgnored private let onSwitchItem: SwitchItem
  @ObservationIgnored private var pendingPlaybackStatus: PlaybackRequestStatus?
  /// 暂停时跳转还没落定就要求播放（确认或取消快退快进、选章节）：等跳到最后一个目标再播，见 `performPendingSeeks`。
  @ObservationIgnored private var playsAfterSeek = false
  @ObservationIgnored private var seekTask: Task<Void, Never>?
  @ObservationIgnored private var eventObservation: AnyCancellable?
  @ObservationIgnored private var positionObservation: AnyCancellable?
  let segments = MediaSegmentObserver()
  let trialReminder = TrialSubscribeReminder()
  @ObservationIgnored private lazy var slowSource = SlowSourceMonitor(
    isShortOfData: { [enginePlayer] in enginePlayer.isShortOfSourceData },
    notify: { [weak self] in self?.postNotice("网速慢，播放可能会反复卡顿") })
  @ObservationIgnored private var queueObservation: AnyCancellable?
  /// 播完时重新查下一集。
  @ObservationIgnored private var nextLookupTask: Task<Void, Never>?
  /// 当前条目已经播完（之后要么接着播下一集，要么退出）。这时换集失败，就没有画面可以留在原处。
  @ObservationIgnored private var currentItemEnded = false
  @ObservationIgnored private var discObservation: AnyCancellable?
  private var choosingDisc = false

  init(
    session: PlaybackSession,
    onExit: @escaping Exit,
    onSwitchItem: @escaping SwitchItem
  ) {
    librarySession = session
    trial = nil
    self.onExit = onExit
    self.onSwitchItem = onSwitchItem
    let player = session.makePlayer()
    enginePlayer = player
    playerAdapter = AetherPlayerAdapter(player: player)
    userSession = UserSession(session: session)
    session.onAutomaticItemReplaced = { [weak self] in self?.itemDidChange(keepingPlaybackStatus: true) }
    session.onEpisodeContextResolved = { [weak self] in
      guard let self, !isStopped, let playbackItem else { return }
      // 只补资料和选集队列，保留播放器、轨道、偏移和分卷观察。
      if playbackItem.baseItem.libraryEpisode?.directory.partial == true,
        self.librarySession?.playback.libraryEpisode?.directory.partial == false {
        queueObservation = nil
        queue = nil
      }
      playbackItem.baseItem = currentDescription()
      segments.refreshModes()
      videoScale = session.rememberedVideoScale ?? videoScale
      updateQueue()
    }
    session.onInterruption = { [weak self] event in self?.presentInterruption(event) }
    session.onNotice = { [weak self] in self?.postNotice($0) }
    discObservation = session.scope.discPicker.$request.map { $0 != nil }.removeDuplicates().sink { [weak self] showing in
      guard let self else { return }
      choosingDisc = showing
      guard !showing, currentItemEnded, !isSwitchingItem else { return }
      Task { @MainActor [weak self] in
        guard let self, !isStopped, !choosingDisc, currentItemEnded, !isSwitchingItem else { return }
        ended()
      }
    }
  }

  init(trial: TrialPlayback, title: String, onExit: @escaping Exit) {
    self.trial = trial
    librarySession = nil
    self.onExit = onExit
    onSwitchItem = { _, completion in completion(.discarded) }
    enginePlayer = trial.player
    playerAdapter = AetherPlayerAdapter(player: trial.player)
    userSession = UserSession(session: nil)
    var item = BaseItemDto(id: nil)
    item.name = title
    playbackItem = MediaPlayerItem(baseItem: item, source: ServerMediaSource(id: "trial", fileSize: trial.fileSize),
      player: trial.player, startSeconds: 0, trial: trial)
  }

  func selectTextStyle(_ style: SubtitleTextStyle, trackID: Int) -> Bool {
    if let librarySession { return librarySession.selectTextStyle(style, trackID: trackID) }
    return trial?.state == .playing && enginePlayer.selectTextStyle(style, trackID: trackID)
  }

  private func postNotice(_ message: String) {
    playbackNotice = playbackNotice.map { $0 + "。" + message } ?? message
  }

  var player: (any MediaPlayer)? { playerAdapter }

  /// 取出并清空待显示的提示。起播遮挡还没揭开时由界面稍后再取，避免提示条被遮挡。
  func consumePlaybackNotice() -> String? {
    defer { playbackNotice = nil }
    return playbackNotice
  }

  var availableRates: [Double] {
    guard trial == nil else { return [] }
    let supported = playerAdapter.supportedRates
    return VideoPlayerDefaults.playbackRates.filter(supported.contains)
  }

  var effectiveRate: Double { enginePlayer.playbackRate }

  /// 所播文件的片长（见 `PlaybackDuration`）：起播后以播放器读到的为准，之前用所选片源的。
  /// 片头片尾和引擎定位只用当前文件的时间。整片进度和章节卡片的时间由 timeline 换算。
  var runtime: Duration? {
    guard let session = librarySession else { return playbackState.duration }
    return session.playback.durationSeconds(playerSeconds: playbackState.duration?.seconds).map { .seconds($0) }
  }

  /// 当前条目，片长换成 `runtime`。
  var item: BaseItemDto {
    var item = playbackItem?.baseItem ?? BaseItemDto(id: librarySession?.item.id)
    item.runTimeTicks = runtime.map { BaseItemDto.ticks(seconds: $0.seconds) }
    return item
  }

  /// 时间轴不完整时只呈现当前文件。其余分段只用已有元数据，不为章节提前取流。
  var chapters: PlaybackChapterList {
    guard let session = librarySession, let item = playbackItem else { return .chapters([]) }
    let timeline = self.timeline
    let language = TranslationHelper.currentLanguage
    if let timeline, let cached = item.chapterCache, cached.timeline == timeline,
      cached.embedded == embeddedChapters, cached.language == language {
      return .chapters(cached.list)
    }

    let server = session.isPlayingSecondaryTitle ? [] : item.serverChapters
    let selectedID = timelinePartID
    // 首段列表返回前就用所选版本的条目号。Emby 合并版本时它可能与取流请求的主条目号不同。
    let currentFileID = selectedID ?? session.playback.versionSource.itemID ?? session.playback.stream.item.id
    let active = item.activePartIndex
    let indices = timeline?.segments.indices ?? (active..<(active + 1))
    var result: [ChapterInfo.FullInfo] = []
    for index in indices {
      let current = index == active
      let segment = timeline?.segments[index]
      let duration = segment.map { ($0.end - $0.start).seconds } ?? runtime?.seconds
      let part = selectedID == nil ? nil : item.parts[index]
      let preview = part.flatMap { part in
        !current || part.acceptsChapters(of: session.playback.stream.version) ? part.chapterPreview : nil
      }
      let remote = PlaybackChapters.preferredServerList(current ? server : [], duration: duration) { preview?.server ?? [] }
      let embedded = current ? embeddedChapters ?? preview?.embedded : preview?.embedded ?? []
      let scope: PlaybackChapters.Scope = if segment != nil {
        .timeline(numberOffset: result.count)
      } else {
        part == nil ? .file : .localPart
      }
      switch PlaybackChapters.resolve(server: remote, embedded: embedded, durationSeconds: duration, scope: scope) {
      case .waitingForPlayer: return .loading
      case .chapters(let list):
        result += ChapterInfo.fullInfo(
          list, placeholderSymbol: item.chapterPlaceholderSymbol, partNumber: part == nil ? nil : index + 1,
          currentFileID: currentFileID, segment: segment)
      }
    }
    if let timeline { item.chapterCache = (timeline, embeddedChapters, language, result) }
    return .chapters(result)
  }

  var state: State {
    if isStopped { return .stopped }
    guard hasStarted else { return .initial }
    if isSwitchingItem { return .loadingItem }
    if interruptionMessage != nil { return .error }
    return playbackState.isReady ? .playback : .preparing
  }

  /// 当前文件的时间。跨段跳转尚未交接时，原文件的章节和上报都不能读到目标段的位置。
  var seconds: Duration {
    if case .local(let position, _, _) = pendingSeek { return position }
    return observedPosition
  }

  private var timelinePartID: String? {
    guard let session = librarySession, !session.isPlayingExtra, !session.isPlayingSecondaryTitle else { return nil }
    return playbackItem?.selectedPartID
  }

  var timeline: PlaybackTimeline? {
    guard let playbackItem, let id = timelinePartID else { return nil }
    return PlaybackTimeline(parts: playbackItem.parts, currentID: id, currentDuration: runtime)
  }

  var timelineRuntime: Duration? { timeline?.duration ?? runtime }

  var timelineSeconds: Duration { elapsed(forChapters: false) }
  var chapterSeconds: Duration { elapsed(forChapters: true) }

  private func elapsed(forChapters: Bool) -> Duration {
    if case .part(_, _, let elapsed) = pendingSeek { return elapsed }
    return timeline?.elapsed(seconds, forChapters: forChapters) ?? seconds
  }

  var isSeeking: Bool { pendingSeek != nil }

  var canControlPlayback: Bool {
    (state == .preparing || state == .playback) && playbackState.isReady
  }

  var canChangeTracks: Bool {
    canControlPlayback && (trial == nil || (trial?.state == .playing && enginePlayer.isPlaybackReady))
  }

  var canSeek: Bool {
    trial == nil && canControlPlayback && playbackState.isSeekable && !item.isLiveStream
  }

  var activity: Activity? {
    switch state {
    case .initial, .loadingItem: return .loading
    case .preparing where !playbackState.isReady: return .loading
    case .error, .stopped: return nil
    case .preparing, .playback: break
    }
    // 用户跳转由 pendingSeek 持有。原生管线断流自救也会报告 isSeeking，不能盖住已耗尽缓冲的重连。
    if pendingSeek != nil { return .seeking }
    if playbackState.isSeeking, sourceStallMessage == nil { return .seeking }
    return playbackState.isBuffering ? .buffering : nil
  }

  /// 读源可能在画面仍正常播放时开始重试，等缓冲耗尽再提示。
  var sourceStallMessage: String? {
    guard isUninterrupted, playbackState.isBuffering else { return nil }
    if let trial, trial.state == .waiting {
      if trial.relocation != nil { return "正在等待文件整理" }
      return trial.waitingForNetwork ? "正在等待网络恢复" : "正在等待下载"
    }
    switch playbackState.sourceStall {
    case .reconnecting: return "正在重新连接…"
    case .exhausted: return "等待片源恢复…"
    case nil: return nil
    }
  }

  /// 已经出画、要求播放，也没有在跳转、换集或重新载入。这时停下来缓冲才是卡顿。
  private var isUninterrupted: Bool {
    state == .playback && !isWaitingForFirstFrame && playbackRequestStatus == .playing && pendingSeek == nil
  }

  var videoSize: CGSize { playerAdapter.videoState.videoSize }

  /// 画面比例。手动选过的按作品记住（剧集取整部剧），下一集和下次播放沿用。
  private(set) var videoScale = VideoScale.original

  func selectVideoScale(_ scale: VideoScale) {
    guard !isStopped else { return }
    videoScale = scale
    librarySession?.rememberVideoScale(scale)
  }

  var anime4K: AetherPlayer.Anime4K? {
    canControlPlayback ? enginePlayer.anime4K : nil
  }

  func changeAnime4K(_ change: AetherPlayer.Anime4KChange, for entry: AetherPlayer.Anime4K) {
    guard anime4K?.generation == entry.generation else { return }
    if !enginePlayer.changeAnime4K(change) {
      postNotice("当前无法调整 Anime4K")
    }
  }

  // MARK: 生命周期

  /// 界面出现时调用：开始收播放器事件，再交给 `PlaybackSession` 起播。
  func start() {
    guard !hasStarted, !isStopped else { return }
    hasStarted = true
    if let trial {
      trial.onPresentationChange = { [weak self] in self?.refreshTrial() }
      refreshTrial()
      return
    }
    guard let session = librarySession else { return }
    observeEvents()
    loadCurrentItem()
    // MP 取流时就换了版本，播放器创建之前还没有提示接收方。
    if case .retry = session.playback.transition.operation {
      postNotice(PlaybackFailureMessage.versionSwitched(to: session.playback.versionSource.name))
    }
  }

  /// 会话已换成新条目（播放中换集、换版本后），上一条目已由会话上报停止：重建条目状态并起播。
  private func itemDidChange(keepingPlaybackStatus: Bool, sameSource: Bool = false) {
    // 中断恢复时拿到播放地址仍可能打不开文件。继续显示原面板和准备状态，等新画面就绪。
    isSwitchingItem = interruptionMessage != nil
    currentItemEnded = false
    cancelPendingSeek()
    pendingPlaybackStatus = nil
    if !keepingPlaybackStatus { playbackRequestStatus = .playing }
    guard hasStarted else { return }
    loadCurrentItem(sameSource: sameSource)
  }

  /// 起播会话里的当前条目，首次起播和换集、换版本共用。倍速在载入后由播放器重新设上（引擎每次载入回到 1 倍速）。
  private func loadCurrentItem(sameSource: Bool = false) {
    guard let session = librarySession else { return }
    playbackNotice = nil
    if sameSource { slowSource.update(.interrupted) } else { slowSource.reset() }
    prepareItem(previous: sameSource ? playbackItem : nil)
    observedPosition = .seconds(session.startSeconds)
    session.start(autoplay: playbackRequestStatus == .playing) { [weak playbackItem] parts in
      playbackItem?.parts = parts
    }
    refreshPlaybackState()
  }

  /// 退出播放。可重复调用；实际停止、显示模式还原和进度上报由外部的退出闭包（结束 `PlaybackSession`）完成。
  func stop() {
    finish(notice: nil)
  }

  private func finish(notice: String?) {
    guard !isStopped else { return }
    isStopped = true
    trial?.onPresentationChange = nil
    interruptionAction = nil
    interruptedItem = nil
    nextLookupTask?.cancel()
    nextLookupTask = nil
    cancelPendingSeek()
    eventObservation = nil
    positionObservation = nil
    segments.stop()
    trialReminder.stop()
    slowSource.update(.interrupted)
    queueObservation = nil
    onExit(notice)
  }

  /// 播放设置里可选的版本：只列能直接播放的片源，多于一个时才显示版本选择。
  /// 只把已确认的附加内容排到最后。其他短版本保留原顺序，标出时长便于辨别。
  static func versions(of version: PlaybackVersion) -> [PlaybackMediaSourceInfo] {
    versions(of: version.sources, current: version.choice)
  }

  static func versions(
    of sources: [ServerMediaSource], current: PlaybackVersionPolicy.Choice? = nil
  ) -> [PlaybackMediaSourceInfo] {
    // 重号不能作为手选目标。能按下标确定当前版本时只保留这一项，否则全部隐藏。
    let unique = PlaybackVersionPolicy.UniqueIDs(sources)
    let versions = PlaybackVersionPolicy.playable(sources).filter {
      $0.index == current?.index || unique[$0.source.id] != nil
    }
    let ordered = versions.filter { $0.role != .extra } + versions.filter { $0.role == .extra }
    return ordered.map { _, source, role in
      var info = PlaybackMediaSourceInfo(source: source)
      if role != .regular, let seconds = source.runtimeSeconds {
        info.lengthNote = PlaybackVersionPolicy.lengthText(seconds: seconds)
      }
      return info
    }
  }

  private func currentDescription() -> BaseItemDto {
    guard let session = librarySession else { return item }
    var baseItem = BaseItemDto.playback(session.playback)
    baseItem.mediaSources = Self.versions(of: session.playback.version)
    return baseItem
  }

  /// 为当前条目建立 `MediaPlayerItem`、片段与队列观察。
  private func prepareItem(previous: MediaPlayerItem?) {
    guard let session = librarySession else { return }
    embeddedChapters = nil
    let item = MediaPlayerItem(
      baseItem: currentDescription(),
      source: session.playback.displayedSource,
      player: enginePlayer,
      startSeconds: session.startSeconds, previous: previous)
    item.versionID = session.playback.displayedVersionID
    item.returnDisc = session.playback.discForReturn?.disc
    item.activePartIndex = session.playback.partIndex
    playbackItem = item
    // 同一文件原位重试时不动，没写进记忆的选择（花絮、光盘副标题）也保留。
    if previous == nil { videoScale = session.rememberedVideoScale ?? .original }
    segments.prepare(self)
    trialReminder.prepare(self)

    updateQueue()
  }

  private func updateQueue() {
    if playbackItem?.baseItem.type == .episode, librarySession?.playback.queueContext != nil {
      if queue == nil {
        let queue = MoviePilotEpisodeQueue()
        self.queue = queue
        queueObservation = queue.observe(self)
      }
    } else {
      queueObservation = nil
      queue = nil
    }
  }

  enum EndAction {
    /// 正在换集，上一集刚好播完：等切换完成。
    case waitForSwitch
    case waitForParts
    case playPart(String)
    case playNext(PlaybackIntent)
    /// 按集播放，但还不知道下一集，或已知的下一集是跳过还没入库的集找到的：重新查一次再决定。
    case lookUpNext
    case exit
  }

  /// 播放键连按两下能做的事。
  enum PlayPauseShortcut: Equatable {
    case segment(MediaSegmentObserver.Action)
    case subscribe(TrialSubscribeReminder.Offer)
  }

  /// 只认屏幕上正提示的动作，提示收起后播放键照常立即暂停。第一下按下时优先跳过片段，即使刚好落在订阅提示的宽限期内。
  func playPauseShortcut(at now: ContinuousClock.Instant) -> PlayPauseShortcut? {
    if let action = segments.action, segments.hint.accepts(action, at: now) { return .segment(action) }
    return trialReminder.offer(at: now).map(PlayPauseShortcut.subscribe)
  }

  /// 第一下之后，到松开和第二下时那件事是否仍然成立。
  func accepts(_ shortcut: PlayPauseShortcut) -> Bool {
    switch shortcut {
    case .segment(let action): segments.action == action
    case .subscribe(let offer): trialReminder.accepts(offer)
    }
  }

  func perform(_ shortcut: PlayPauseShortcut) {
    switch shortcut {
    case .segment(let action): segments.perform(action)
    case .subscribe(let offer): trialReminder.perform(offer)
    }
  }

  /// 播完后怎么做：有下一集就接着播，否则退出（与 Swiftfin `MediaSession.ended` 相同）。
  /// 按集播放时，还不知道下一集（开播时没找到、或查询还没回来），或已知的下一集跳过了当时还没入库的集，
  /// 先重新查一次：播放期间那几集可能刚入库，应按顺序接上。
  /// 不看“能否控制播放”：播完时播放器可能已经报告不再就绪。
  static func endAction(
    isSwitchingItem: Bool, isSeeking: Bool, isLiveStream: Bool,
    nextItem: PlaybackIntent?, canLookUpNext: Bool = false, nextNeedsRecheck: Bool = false, isExtra: Bool = false,
    loadingParts: Bool = false, nextPartID: String? = nil, partsUnavailable: Bool = false
  ) -> EndAction {
    if isSwitchingItem { return .waitForSwitch }
    guard !isSeeking, !isLiveStream, !isExtra else { return .exit }
    if loadingParts { return .waitForParts }
    if let nextPartID { return .playPart(nextPartID) }
    // 末段正常结束就按普通剧集连播。分段列表缺失时，不能把首段当成末段。
    if partsUnavailable { return .exit }
    if canLookUpNext, nextItem == nil || nextNeedsRecheck { return .lookUpNext }
    if let nextItem { return .playNext(nextItem) }
    return .exit
  }

  private func ended() {
    guard let session = librarySession else { return }
    currentItemEnded = true
    guard !choosingDisc else { return }
    // 连按合并期间也已选定要切换的文件，不能让旧段的结束事件抢先接段或退出。
    if case .part = pendingSeek { return }
    let nextPart = session.playback.currentPartIndex.flatMap {
      session.item.parts.dropFirst($0 + 1).first
    }
    switch Self.endAction(
      isSwitchingItem: isSwitchingItem, isSeeking: isSeeking, isLiveStream: item.isLiveStream,
      nextItem: queue?.nextItem,
      canLookUpNext: queue?.canLookUpNext == true, nextNeedsRecheck: queue?.nextNeedsRecheck == true,
      isExtra: session.isPlayingExtra, loadingParts: session.partLoad != nil,
      nextPartID: nextPart?.id, partsUnavailable: session.item.hasMultipleParts && session.item.parts.isEmpty)
    {
    case .waitForSwitch: break
    case .waitForParts:
      guard let load = session.partLoad else { return }
      isSwitchingItem = true
      nextLookupTask = Task { [weak self] in
        await load.value
        guard let self, !Task.isCancelled, !self.isStopped, self.librarySession?.scope.canContinue == true else { return }
        self.nextLookupTask = nil
        self.isSwitchingItem = false
        self.ended()
      }
    case .playPart(let id): switchPlayback(.part(id, .automatic))
    case .playNext(let next): playNewItem(intent: next, skippingCredits: false, automatic: true)
    case .lookUpNext:
      guard let queue else { return stop() }
      lookUpNextAfterEnd(queue)
    case .exit: stop()
    }
  }

  /// 重新查下一集，查询期间显示加载中；查到就接着播，查不到就退出并说明原因（已是最后一集时不说明）。
  /// 期间用户退出，或手动换了集（`playNewItem` 取消这次查询），结果都丢弃。
  private func lookUpNextAfterEnd(_ episodeQueue: any MediaPlayerQueue) {
    isSwitchingItem = true
    nextLookupTask?.cancel()
    guard let session = librarySession else { return }
    let endedItemID = session.playback.queueItemID
    nextLookupTask = Task { [weak self] in
      let result = await episodeQueue.lookUpNext()
      guard let self, !Task.isCancelled, !self.isStopped, self.librarySession?.playback.queueItemID == endedItemID else { return }
      self.nextLookupTask = nil
      self.isSwitchingItem = false
      switch result {
      case .play(let intent): self.playNewItem(intent: intent, skippingCredits: false, automatic: true)
      case .unavailable(let reason): self.finish(notice: reason)
      }
    }
  }

  // MARK: 播放控制

  /// 暂停中、跳转还没落定时要求播放，先不让播放器播：否则先从跳转前的画面播一会儿再跳，跳转失败就从错的位置接着播。
  /// 界面先显示为播放，跳到最后一个目标后再播（见 `performPendingSeeks`）；其间暂停就不再播。正在播放时照常边播边跳。
  func setPlaybackRequestStatus(status: PlaybackRequestStatus) {
    guard !isStopped, interruptionMessage == nil else { return }
    if let trial {
      playbackRequestStatus = status
      trial.setPaused(status == .paused)
      return
    }
    let waitsForSeek =
      status == .playing && pendingSeek != nil && (playbackRequestStatus == .paused || playsAfterSeek)
    playbackRequestStatus = status
    playsAfterSeek = false
    guard hasStarted else { return }
    pendingPlaybackStatus = status
    if waitsForSeek {
      playsAfterSeek = true
      return
    }
    switch status {
    case .playing: enginePlayer.play()
    case .paused: enginePlayer.pause()
    }
  }

  func selectChapter(_ chapter: ChapterInfo.FullInfo) {
    guard canSeek, let target = chapters.loaded.first(where: { $0.id == chapter.id }) else { return }
    if let id = target.partID, id != playbackItem?.selectedPartID {
      let start: PlaybackSwitch.PartStart = target.chapterInfo.isGenerated ? .seek(target.localStart) : .chapter(target.localStart)
      guard scheduleSeek(.part(id: id, start: start, elapsed: target.startSeconds)) else { return }
    } else {
      guard seek(to: target.localStart, discChapterID: target.chapterInfo.discChapterID) else { return }
    }
    setPlaybackRequestStatus(status: .playing)
  }

  func selectPart(_ id: String) {
    guard canControlPlayback, !isSeeking, let item = playbackItem,
      item.selectedPartID != id, item.parts.contains(where: { $0.id == id })
    else { return }
    switchPlayback(.part(id, .manual))
  }

  @discardableResult
  func selectDiscTitle(_ id: Int) -> Bool {
    guard canControlPlayback, !isSeeking else { return false }
    guard let session = librarySession else { return false }
    if let disc = session.playback.stream.primary.payload.disc {
      do {
        if try disc.needsMeasurement(id) {
          isSwitchingItem = true
          nextLookupTask?.cancel()
          nextLookupTask = Task { [weak self] in
            var message: String?
            do { try await disc.prepareTitle(id) }
            catch { message = error.localizedDescription }
            guard let self, !Task.isCancelled else { return }
            self.nextLookupTask = nil
            self.isSwitchingItem = false
            guard self.librarySession?.playback.stream.primary.payload.disc === disc, !self.isStopped else { return }
            if message == nil, self.selectDiscTitle(id) { return }
            self.finishFailedSwitch(message)
          }
          return true
        }
      } catch {
        commandError = error.localizedDescription
        return false
      }
    }
    guard session.selectDiscTitle(id) else { return false }
    currentItemEnded = false
    playbackItem?.resetSubtitleSelection()
    // 副标题里改的比例只在当时有效，回到正片恢复这部片的选择。
    videoScale = session.rememberedVideoScale ?? .original
    embeddedChapters = nil
    pendingPlaybackStatus = nil
    playbackRequestStatus = .playing
    commandError = nil
    refreshPlaybackState()
    return true
  }

  func togglePlayPause() {
    guard canControlPlayback else { return }
    setPlaybackRequestStatus(status: playbackRequestStatus == .playing ? .paused : .playing)
  }

  @discardableResult
  func seek(to position: Duration, discChapterID: Int? = nil, skippingIntro: Bool = false) -> Bool {
    guard canSeek else { return false }
    let limit = runtime
    let target = max(.zero, limit.map { min(position, $0) } ?? position)
    // 片头按已确认的时钟判断，节流显示的位置可能已经等于目标。
    if !skippingIntro, pendingSeek == nil, discChapterID == nil, target == observedPosition { return true }
    return scheduleSeek(.local(target, discChapterID: discChapterID, skippingIntro: skippingIntro))
  }

  /// 从整片开头播放只需要首段编号，不依赖其余各段的片长。
  func playFromBeginning() {
    guard canSeek else { return }
    guard let session = librarySession else { return }
    if session.playback.isAdditionalPart, !session.isPlayingSecondaryTitle, let first = session.item.parts.first {
      _ = scheduleSeek(.part(id: first.id, start: .seek(.zero), elapsed: .zero))
    } else {
      seek(to: .zero)
    }
    setPlaybackRequestStatus(status: .playing)
  }

  /// 预览只能读当前文件。扫过其他段时仍显示整片时间，确认后才允许切流。
  func previewPosition(at position: Duration, using timeline: PlaybackTimeline?) -> Duration? {
    guard canSeek, let runtime else { return nil }
    let local: Duration
    if let timeline {
      let target = timeline.target(at: position)
      guard target.index == timeline.index else { return nil }
      local = target.local
    } else {
      local = position
    }
    guard local >= .zero, local <= VideoPlayer.ViewState.Scan.upperBound(runtime: runtime) else { return nil }
    return local
  }

  @discardableResult
  func seekOnTimeline(to position: Duration, using timeline: PlaybackTimeline?) -> Bool {
    guard canSeek else { return false }
    guard let timeline else { return seek(to: position) }
    let target = timeline.target(at: position)
    if target.index == timeline.index { return seek(to: target.local) }
    let segment = timeline.segments[target.index]
    // 拖到整条进度条的最右端时留出片尾，避免从文件末尾起播。
    let local = position >= timeline.duration
      ? VideoPlayer.ViewState.Scan.upperBound(runtime: segment.end - segment.start) : target.local
    return scheduleSeek(.part(id: target.id, start: .seek(local), elapsed: segment.start + local))
  }

  @discardableResult
  func seek(by offset: Duration) -> Bool {
    seekOnTimeline(to: timelineSeconds + offset, using: timeline)
  }

  private func scheduleSeek(_ next: SeekTarget) -> Bool {
    commandError = nil
    guard pendingSeek != next else { return true }
    segments.seekStarted()
    slowSource.update(.interrupted)
    pendingSeek = next
    if seekTask == nil {
      seekTask = Task { [weak self] in await self?.performPendingSeeks() }
    }
    return true
  }

  /// 一次只发一个跳转；进行中又有新目标时，完成后接着跳到最新目标。
  /// 跳完最后一个目标再处理等着的播放（见 `setPlaybackRequestStatus`）：跳转失败就停在暂停，不从没确认的位置播。
  private func performPendingSeeks() async {
    defer { if !Task.isCancelled { seekTask = nil } }
    while pendingSeek != nil {
      // 合并连按，不推迟界面对每次按键的响应。
      try? await Task.sleep(for: .milliseconds(80))
      guard !Task.isCancelled, !isStopped, let target = pendingSeek else { return }
      if case .part(let id, let start, _) = target, !isSwitchingItem {
        switchPlayback(.part(id, start))
        return
      }
      guard canSeek, case .local(let position, let chapter, let skippingIntro) = target else {
        // 重新载入、换集等：没跳，播放照原来的要求。
        pendingSeek = nil
        resumeAfterSeek(landed: true)
        return
      }
      let generation = enginePlayer.generation
      let succeeded = await enginePlayer.seek(to: position.seconds, discChapterID: chapter)
      guard !Task.isCancelled, !isStopped else { return }
      if pendingSeek == target {
        pendingSeek = nil
        if !succeeded { commandError = L10n.unableToSeek }
        // 只有最终成功的请求能收起片头提示或按实际落点更新暂停菜单。
        if succeeded, generation == enginePlayer.generation {
          if skippingIntro { segments.introSkipLanded() }
          if playbackRequestStatus == .paused, let position = librarySession?.positionAfterSeek {
            segments.confirm(position, playing: false, generation: generation)
          }
        }
        // 跳转中播放器重新载入（换音轨、回前台）会让这次跳转算作失败。已经知道不能跳转时，与上面没跳一样，照原来的要求播放；
        // 播放器事件还没到、仍显示可跳转时，按失败处理：停在暂停、提示无法跳转，再按一次播放即可。
        resumeAfterSeek(landed: succeeded || !canSeek)
      }
    }
  }

  private func cancelPendingSeek() {
    seekTask?.cancel()
    seekTask = nil
    pendingSeek = nil
    playsAfterSeek = false
  }

  private func resumeAfterSeek(landed: Bool) {
    guard playsAfterSeek else { return }
    playsAfterSeek = false
    if landed {
      enginePlayer.play()
    } else {
      setPlaybackRequestStatus(status: .paused)
    }
  }

  /// 换集、换版本或切段准备失败：当前条目还在播，就留在原处、提示原因；已经播完（自动接段、接集或手动切换时刚好播完），
  /// 画面停在片尾、一直显示加载中，只能退出并说明原因。被丢弃（播放已结束、账号已切换）时没有原因可说。
  enum SwitchFailureAction: Equatable {
    case stay(error: String?)
    case exit(notice: String?)
  }

  static func afterFailedSwitch(message: String?, currentItemEnded: Bool) -> SwitchFailureAction {
    currentItemEnded ? .exit(notice: message) : .stay(error: message)
  }

  private func restoreInterruptedItem() {
    guard let interruptedItem, playbackItem !== interruptedItem else { return }
    playbackItem = interruptedItem
    playbackNotice = nil
  }

  private func presentInterruption(_ event: PlaybackSession.InterruptionEvent) {
    guard !isStopped else { return }
    slowSource.update(.interrupted)
    switch event {
    case .interrupted(let message):
      let local = Duration.seconds(librarySession?.interruption?.position ?? 0)
      interruptedItem = playbackItem
      interruptionElapsed = timeline?.elapsed(local) ?? local
      interruptionMessage = message
      if trialReminder.editing != nil {
        // 面板临时暂停的播放由重试接续，不再唤醒已中断的文件。
        trialReminder.endEditing(resumePlayback: false)
        playbackRequestStatus = .playing
      }
    case .restartFailed(let reason):
      restoreInterruptedItem()
      interruptionMessage = pendingVersion.map { version in
        let title = version.displayTitle
        return PlaybackFailureMessage.versionFailed(title == .emptyDash ? nil : title, reason: reason)
      } ?? reason
    }
    interruptionAction = nil
    nextLookupTask?.cancel()
    nextLookupTask = nil
    isWaitingForFirstFrame = false
    cancelPendingSeek()
    pendingPlaybackStatus = nil
    isSwitchingItem = false
    commandError = nil
  }

  /// 取流失败时服务器可能已移除所选版本，提示沿用用户在菜单里看到的名称。
  var pendingVersion: PlaybackMediaSourceInfo? {
    guard let session = librarySession, case .version(let id) = interruptionAction else { return nil }
    return Self.versions(of: session.interruptedPlayback.version).first { $0.id == id }
  }

  var alternativeVersions: [PlaybackMediaSourceInfo] {
    guard let session = librarySession else { return [] }
    let original = session.interruptedPlayback
    let pending: String? = if case .version(let id) = interruptionAction { id } else { nil }
    let ids = Set(PlaybackSwitch.alternatives(to: original, excluding: pending).map(\.id))
    return Self.versions(of: original.version).filter { $0.id.map(ids.contains) == true }
  }

  /// 面板始终对应出错时的条目。若先前的选择已经交给引擎，还要恢复原条目的音轨和字幕偏移。
  private func beginInterruptionAction(_ action: InterruptionAction) -> Bool {
    guard let session = librarySession, !isStopped, !session.isStopped, interruptionMessage != nil, session.scope.canContinue,
      interruptionAction != .openLibrary, interruptionAction != action else { return false }
    if interruptionAction != nil {
      session.cancelRestart()
      restoreInterruptedItem()
    }
    guard session.interruption != nil else { return false }
    interruptionAction = action
    isSwitchingItem = action != .openLibrary
    return true
  }

  func retryPlayback(versionID: String? = nil) {
    if let versionID, !alternativeVersions.contains(where: { $0.id == versionID }) { return }
    // 换版中改回原版本等同于重试，保留原文件的分段和选轨。
    guard let session = librarySession else { return }
    let target = versionID == session.interruptedPlayback.displayedVersionID ? nil : versionID
    guard beginInterruptionAction(target.map(InterruptionAction.version) ?? .retry) else { return }
    switchPlayback(.restart(versionID: target))
  }

  func openLibrary(_ url: URL, using openURL: OpenURLAction) {
    guard librarySession?.scope.apiService?.playbackAvailability.canReadMediaRows == true,
      beginInterruptionAction(.openLibrary) else { return }
    openURL(url) { [weak self] accepted in
      guard let self, !self.isStopped, let session = self.librarySession, !session.isStopped, session.scope.isActive,
        self.interruptionAction == .openLibrary else { return }
      if accepted {
        self.stop()
      } else {
        self.interruptionAction = nil
        self.interruptionMessage = MediaLibraryAppLink.openFailureMessage
      }
    }
  }

  /// 改播另一集或另一个版本（Swiftfin 的 `playNewItem`）。取代仍在进行的播完查询。
  func playNewItem(intent: PlaybackIntent) {
    playNewItem(intent: intent, skippingCredits: false)
  }

  func playNewItem(intent: PlaybackIntent, skippingCredits: Bool, automatic: Bool = false) {
    guard !isStopped, interruptionMessage == nil, let itemID = intent.item.playbackItemID else { return }
    var episode = intent.item.queuedEpisode
    if automatic, case .adjacent(.next, _) = episode?.gapFallback { episode?.gapFallback = .autoplay }
    switchPlayback(.item(
      itemID, sourceID: intent.configuration.mediaSourceID,
      position: intent.configuration.startSeconds?.seconds ?? 0, episode: episode,
      skippingCredits: skippingCredits, libraryEpisode: intent.item.libraryEpisode))
  }

  func returnToDisc() {
    guard !isStopped, interruptionMessage == nil else { return }
    guard let disc = librarySession?.playback.discForReturn else {
      postNotice("蓝光原盘已不可用，请从详情页重新打开")
      return
    }
    switchPlayback(.disc(disc))
  }

  private func switchPlayback(_ request: PlaybackSwitch) {
    nextLookupTask?.cancel()
    nextLookupTask = nil
    // 换集、换版取代旧跳转。尚未交给引擎的播放请求一起撤销，准备失败时原文件仍暂停。
    // 跨段跳转本身则需保留目标和播放意图，直到交接完成。
    let replacesItem = switch request {
    case .item, .disc: true
    default: false
    }
    if replacesItem {
      if playsAfterSeek {
        playbackRequestStatus = .paused
        pendingPlaybackStatus = nil
      }
      cancelPendingSeek()
    }
    isSwitchingItem = true
    slowSource.update(.interrupted)
    onSwitchItem(request) {
      [weak self] result in
      guard let self, !self.isStopped else { return }
      let message: String?
      switch result {
      case .switched:
        if case .restart(let versionID) = request {
          self.itemDidChange(keepingPlaybackStatus: true, sameSource: versionID == nil)
        } else {
          self.itemDidChange(keepingPlaybackStatus: request.isPartSeek)
          if case .item(_, nil, _, let requested?, _, nil) = request, requested.gapFallback != nil,
            let actual = self.librarySession?.episode?.episode, actual.tmdbEpisodeID != requested.episode.tmdbEpisodeID {
            let skipped = requested.episode
            let label = skipped.episodeNumber.map { "第 \(skipped.seasonNumber) 季 第 \($0) 集" }
              ?? skipped.name?.nilIfBlank ?? "目标剧集"
            self.postNotice("\(label) 暂时无法播放，已跳过")
          }
        }
        return
      case .failed(let reason): message = reason
      case .discarded: message = nil
      }
      self.isSwitchingItem = false
      if let interruption = self.librarySession?.interruption {
        let reason = message ?? interruption.message
        self.presentInterruption(request.isRestart && message != nil ? .restartFailed(reason) : .interrupted(reason))
        return
      }
      if case .part = self.pendingSeek {
        self.pendingSeek = nil
        self.resumeAfterSeek(landed: false)
      }
      self.finishFailedSwitch(message)
    }
  }

  private func finishFailedSwitch(_ message: String?) {
    switch Self.afterFailedSwitch(message: message, currentItemEnded: currentItemEnded) {
    case .stay(let error): if let error { commandError = error }
    case .exit(let notice): finish(notice: notice)
    }
  }

  /// 画中画：tvOS 播放不提供（Swiftfin tvOS 也去掉了画中画按钮）。
  func startPictureInPicture() {}

  func stopPictureInPicture() {}

  // 只取已经验证并展示的画面时间。缺块重载会先清空引擎，不能把它当成新一集。
  private func refreshTrial() {
    guard let trial, !isStopped else { return }
    let ready = trial.state == .playing && enginePlayer.hasFirstFrame
    if ready, !enginePlayer.isAwaitingDisplaySwitch, isWaitingForFirstFrame {
      isWaitingForFirstFrame = false
    }
    var next = playbackState
    next.isReady = !isWaitingForFirstFrame
    next.isBuffering = next.isReady && !trial.paused && (!ready || enginePlayer.isBuffering)
    if ready {
      if enginePlayer.isPlaybackReady {
        next.showsAudioButton = enginePlayer.audioTracks.count > 1
        next.showsSubtitleButton = !enginePlayer.subtitleTracks.isEmpty
      }
      let seconds = enginePlayer.duration
      if seconds.isFinite, seconds > 0 { next.duration = .seconds(seconds) }
      if let picture = enginePlayer.trialProgressClock?.picture, picture.isFinite, picture > observedPosition.seconds {
        publishPosition(.seconds(picture))
      }
    }
    if playbackState != next { playbackState = next }
    let status: PlaybackRequestStatus = trial.paused ? .paused : .playing
    if playbackRequestStatus != status { playbackRequestStatus = status }
  }

  // MARK: 播放器事件

  /// 用户发出的播放/暂停在播放器确认前保持；之后跟随播放器的实际暂停状态（与 Swiftfin MPVMediaPlayer 相同）。
  private func observeEvents() {
    eventObservation = enginePlayer.observe { [weak self] event, generation in
      guard let self, !self.isStopped else { return }
      self.handlePlayerEvent(event, generation: generation)
    }
    positionObservation = enginePlayer.observePosition { [weak self] position in
      guard let self, !self.isStopped, position.isFinite else { return }
      self.publishPosition(.milliseconds(Int64(max(0, position) * 1000)))
    }
  }

  /// 处理一条播放器事件（测试也直接调用它模拟播放器）。`generation` 是事件所属的那次载入（`AetherPlayer.generation`）：
  /// 换条目后才处理到的上一条目的事件（比如播完）不能算到新条目头上，直接丢弃。失败由 `PlaybackSession` 处理。
  func handlePlayerEvent(_ event: AetherPlayer.Event, generation: UInt64) {
    guard librarySession != nil, !isStopped, generation == enginePlayer.generation else { return }
    if interruptionMessage != nil {
      // 准备完成前仍会收到旧文件的事件。交接后，暂停载入也会发布首帧，不必等待播放时钟走动。
      guard isSwitchingItem, librarySession?.interruption == nil else { return }
      switch event {
      case .updated where enginePlayer.hasFirstFrame, .positionConfirmed, .statusChanged(.ended):
        isSwitchingItem = false
        interruptionAction = nil
        interruptedItem = nil
        interruptionMessage = nil
        if case .positionConfirmed = event {
          refreshPlaybackState()
          syncPlaybackRequestStatus()
        }
      default: return
      }
    }
    switch event {
    case .statusChanged(.ended):
      ended()
      guard !isStopped else { return }
      refreshPlaybackState()
      syncPlaybackRequestStatus()
    case .statusChanged, .updated:
      refreshPlaybackState()
      syncPlaybackRequestStatus()
    case .positionConfirmed(let position, let playing):
      segments.confirm(position, playing: playing, generation: generation)
      trialReminder.confirm(position, playing: playing)
      if playing, isUninterrupted { slowSource.playbackAdvanced(to: position) }
    case .seekStarted:
      segments.seekStarted()
      // 卡住时引擎会自己跳转来恢复，那仍是同一次卡顿。
      if !playbackState.isBuffering { slowSource.update(.interrupted) }
    case .seekLanded(let position):
      // 系统拖动没有应用内的 pendingSeek，本地请求则等 performPendingSeeks 确认最终目标。
      if !isSeeking, playbackRequestStatus == .paused {
        segments.confirm(position, playing: false, generation: generation)
      }
    case .failed, .tracksConfirmed:
      break
    }
    guard !isStopped else { return }
    slowSource.update(stallState)
  }

  private var stallState: SlowSourceMonitor.Playback {
    guard isUninterrupted else { return .interrupted }
    guard playbackState.isBuffering else { return .running }
    return playbackState.sourceStall == nil ? .stalled : .disconnected
  }

  /// 界面上播放位置的最小刷新步长。
  static let positionPublishStep: Duration = .milliseconds(250)

  /// 播放器每秒报约 10 次位置；控制条显示时进度条和时间若跟着每次重算，真机上主线程占用明显。
  /// 进度条一像素就是好几秒，时间文字按秒显示，因此位置变化满 0.25 秒才更新界面（Swiftfin 原版每帧更新）。
  /// 跳转目标仍立即显示（见 `seconds`）；向 Emby 上报的进度直接读播放器，不受影响。
  private func publishPosition(_ position: Duration) {
    let delta = position > observedPosition ? position - observedPosition : observedPosition - position
    guard delta >= Self.positionPublishStep || (position == .zero && observedPosition != .zero) else { return }
    observedPosition = position
  }

  /// 从播放器读一次就绪、可跳转、缓冲与时长；没变就不写，避免界面重建。
  private func refreshPlaybackState() {
    // 首帧、播放状态和显示模式等待结束都会发来播放器事件，无需轮询或另设超时。
    if isWaitingForFirstFrame, DisplayModeGate.canRevealVideo(
      status: enginePlayer.status, hasFirstFrame: enginePlayer.hasFirstFrame,
      isAwaitingDisplaySwitch: enginePlayer.isAwaitingDisplaySwitch)
    {
      isWaitingForFirstFrame = false
    }
    let duration = enginePlayer.duration
    let ready = hasStarted && enginePlayer.isPlaybackReady
    let next = PlaybackState(
      isReady: ready,
      isSeekable: enginePlayer.isSeekable || enginePlayer.status == .ended,
      isSeeking: enginePlayer.isSeeking,
      isBuffering: enginePlayer.isBuffering,
      sourceStall: enginePlayer.sourceStall,
      showsAudioButton: ready ? enginePlayer.audioTracks.count > 1 : playbackState.showsAudioButton,
      showsSubtitleButton: ready ? !enginePlayer.subtitleTracks.isEmpty : playbackState.showsSubtitleButton,
      rebufferFraction: enginePlayer.isBuffering ? enginePlayer.rebufferFraction : nil,
      duration: duration.isFinite && duration > 0 ? .milliseconds(Int64(duration * 1000)) : nil)
    if playbackState != next {
      playbackState = next
    }
    // 片段识别与观看进度共用实测片长，保留进度条显示时省略的毫秒以下精度。
    segments.updateDuration(librarySession?.playback.durationSeconds(playerSeconds: enginePlayer.settledDuration))
    // 播放器知道章节时每次都跟上（之后还可能换算到新的时间轴，见 `AetherPlayer.chapters`）；
    // 还不知道时（载入、换音轨或回前台重建中）保留上次的，不闪成按片长分段。换条目时由 `prepareItem` 清空。
    if let chapters = enginePlayer.chapters, embeddedChapters != chapters {
      embeddedChapters = chapters
    }
  }

  private func syncPlaybackRequestStatus() {
    guard enginePlayer.isPlaybackReady, canControlPlayback else { return }
    let observed: PlaybackRequestStatus
    switch enginePlayer.status {
    case .paused: observed = .paused
    case .playing: observed = .playing
    default: return
    }
    guard pendingPlaybackStatus == nil || pendingPlaybackStatus == observed else { return }
    pendingPlaybackStatus = nil
    if playbackRequestStatus != observed {
      playbackRequestStatus = observed
    }
  }

}

// MARK: - 按集队列

/// 按集队列跟随的播放界面（见 MoviePilotEpisodeQueue.swift）。
extension MediaSession: EpisodeQueueHost {
  var currentItem: BaseItemDto? { playbackItem?.baseItem }
  var episodeSource: any EpisodeQueueSource { userSession }
}

extension UserSession: EpisodeQueueSource {}

// MARK: - MediaPlayerItem

/// 与 Swiftfin `MediaPlayerItem` 同名：当前条目、片源、轨道选择、偏移与预览图。轨道选择直接读写 `AetherPlayer`。
/// 字幕关闭时记住所选轨道，再打开时恢复。
@MainActor
@Observable
final class MediaPlayerItem {
  nonisolated deinit {}

  fileprivate(set) var baseItem: BaseItemDto
  let mediaSource: PlaybackMediaSourceInfo
  /// 服务器给所播片源的章节。播放界面显示的章节由 `MediaSession.chapters` 按片长和播放器读到的章节算出。
  let serverChapters: [ServerChapter]
  /// 没有截图的章节卡片、光盘标题卡片显示的图标：电影、剧集各用自己的。其他类型现在不会起播（见 `PlaybackError.unsupportedItemType`），
  /// 万一有也用中性的图片图标，不装成电影。
  let chapterPlaceholderSymbol: String
  var configuration = MediaPlaybackConfiguration()

  @ObservationIgnored private let player: AetherPlayer
  private let trial: TrialPlayback?
  /// 字幕关闭时记住的轨道；nil 表示还没选过，打开时用默认轨道。
  private var disabledSubtitleTrackIndex: Int? {
    get { player.disabledSubtitleTrackID }
    set { player.disabledSubtitleTrackID = newValue }
  }

  var audioOffset: Duration = .zero {
    didSet { player.setAudioDelay(audioOffset.seconds) }
  }

  var subtitleOffset: Duration = .zero {
    didSet { player.setSubtitleDelay(subtitleOffset.seconds) }
  }

  /// MoviePilot-TV 不提供第二字幕。
  var secondarySubtitleOffset: Duration = .zero

  init(
    baseItem: BaseItemDto, source: ServerMediaSource, player: AetherPlayer, startSeconds: Double,
    previous: MediaPlayerItem? = nil, trial: TrialPlayback? = nil
  ) {
    self.trial = trial
    self.baseItem = baseItem
    mediaSource = PlaybackMediaSourceInfo(source: source)
    versionID = source.id
    self.player = player
    if let previous {
      audioOffset = previous.audioOffset
      subtitleOffset = previous.subtitleOffset
    }
    serverChapters = source.chapters
    let placeholderSymbol: String
    switch baseItem.type {
    case .movie: placeholderSymbol = AppSymbol.movie
    case .episode: placeholderSymbol = AppSymbol.tv
    default: placeholderSymbol = AppSymbol.imagePlaceholder
    }
    chapterPlaceholderSymbol = placeholderSymbol
    var configuration = MediaPlaybackConfiguration()
    configuration.startSeconds = .milliseconds(Int64(startSeconds * 1000))
    configuration.selectMediaSource(id: source.id)
    self.configuration = configuration
  }

  /// 面板和工具栏都随播放状态刷新。只在章节或片长变化时重排整部影片的卡片。
  @ObservationIgnored fileprivate var chapterCache: (
    timeline: PlaybackTimeline, embedded: [ServerChapter]?, language: AppLanguage, list: [ChapterInfo.FullInfo]
  )?
  fileprivate(set) var parts: [PlaybackPart] = [] {
    didSet { chapterCache = nil }
  }
  fileprivate(set) var versionID: String?
  /// 这次播放里播过关联的蓝光原盘，换到普通版本后还能切回。
  fileprivate weak var returnDisc: BluRayDisc?
  var offersDisc: Bool { returnDisc?.canReturn == true }
  fileprivate var activePartIndex = 0
  var selectedPartID: String? {
    guard parts.count > 1, parts.indices.contains(activePartIndex) else { return nil }
    return parts[activePartIndex].id
  }

  var discTitles: [PlayerDiscTitle] { player.discTitles }
  #if DEBUG || TESTING
  var discScan: DiscScanReport? { player.discScan }
  #endif
  var selectedDiscTitleID: Int? { player.displayedDiscTitleID ?? player.selectedDiscTitleID }
  /// 有不止一个标题、且知道正在播哪个时，播放界面才给「标题」页签。
  var showsDiscTitles: Bool { discTitles.count > 1 && selectedDiscTitleID != nil }

  func resetSubtitleSelection() {
    disabledSubtitleTrackIndex = nil
    subtitleOffset = .zero
  }

  private var canSelectTracks: Bool { player.isPlaybackReady && (trial == nil || trial?.state == .playing) }

  private func stream(for track: PlayerTrack, offset: Int, type: MediaStreamType) -> MediaStream {
    MediaStream(
      index: track.id,
      type: type,
      displayTitle: PlayerTrackLabel.text(for: track, index: offset),
      codec: track.codec)
  }

  var audioStreams: [MediaStream] {
    player.audioTracks.enumerated().map { stream(for: $1, offset: $0, type: .audio) }
  }

  var subtitleStreams: [MediaStream] {
    player.subtitleTracks.enumerated().map { stream(for: $1, offset: $0, type: .subtitle) }
  }

  /// MoviePilot-TV 不提供第二字幕。
  var secondarySubtitleStreams: [MediaStream] { [] }
  var supportsSecondarySubtitles: Bool { false }
  /// MoviePilot-TV 不提供“向后跳转时临时显示字幕”。
  var isShowingSubtitlesOnSkipBack: Bool { false }

  /// 换音轨时引擎在原位置重建这一条目，画面会停顿一下。
  var selectedAudioStreamIndex: Int? {
    get { player.selectedAudioTrackID }
    set {
      guard canSelectTracks, let newValue, newValue != player.selectedAudioTrackID,
        player.audioTracks.contains(where: { $0.id == newValue })
      else { return }
      player.selectAudioTrack(newValue)
    }
  }

  var selectedSubtitleStreamIndex: Int? {
    player.selectedSubtitleTrackID
  }

  var selectedSecondarySubtitleStreamIndex: Int? { nil }

  var subtitleMode: TrackSettings.Mode { player.subtitleMode }

  var subtitlesEnabled: Bool {
    subtitleMode != .off && player.selectedSubtitleTrackID != nil
  }

  var subtitlesRequested: Bool { subtitlesEnabled || player.loadingSubtitleTrackID != nil }

  func subtitleTrackIndex(secondary: Bool) -> Int {
    guard !secondary else { return -1 }
    let index = player.loadingSubtitleTrackID ?? player.selectedSubtitleTrackID
      ?? disabledSubtitleTrackIndex ?? defaultSubtitleTrackIndex
    guard player.subtitleTracks.contains(where: { $0.id == index }) else { return -1 }
    return index
  }

  private var defaultSubtitleTrackIndex: Int {
    player.subtitleTracks.first(where: \.isDefault)?.id ?? player.subtitleTracks.first?.id ?? -1
  }

  /// 字幕开着时切换轨道（选“无”即关闭）；关着时只记住，下次打开用它。
  func setSubtitleTrack(index: Int, secondary: Bool) {
    guard !secondary, canSelectTracks,
      index == -1 || player.subtitleTracks.contains(where: { $0.id == index })
    else { return }
    if subtitlesRequested {
      if index == -1 { disabledSubtitleTrackIndex = -1 }
      selectSubtitle(index)
    } else {
      disabledSubtitleTrackIndex = index
    }
  }

  func setSubtitlesEnabled(_ enabled: Bool) {
    guard canSelectTracks, enabled != subtitlesRequested || (enabled && subtitleMode == .forcedOnly) else { return }
    if enabled {
      let current = subtitleTrackIndex(secondary: false)
      var index = subtitleMode == .forcedOnly
        ? (player.fullSubtitleTrackID(fallback: current >= 0 ? current : nil) ?? -1)
        : current
      if index < 0 { index = defaultSubtitleTrackIndex }
      disabledSubtitleTrackIndex = nil
      selectSubtitle(index)
    } else {
      disabledSubtitleTrackIndex = player.selectedSubtitleTrackID ?? player.lastConfirmedSubtitleTrackID
      selectSubtitle(-1)
    }
  }

  private func selectSubtitle(_ index: Int) {
    let track = player.subtitleTracks.first { $0.id == index }
    if subtitleMode == .forcedOnly || player.loadingSubtitleTrackID != nil || player.selectedSubtitleTrackID != track?.id {
      player.selectSubtitleTrack(track?.id)
    }
  }

  /// 从当前位置继续播放同一条目（换版本用）。
  func resumingIntent(at seconds: Duration) -> PlaybackIntent {
    var configuration = configuration
    configuration.startSeconds = seconds
    return PlaybackIntent(item: baseItem, configuration: configuration)
  }
}

/// 轨道显示名：片源写了标题就只用标题，否则用语言加编码。
enum PlayerTrackLabel {
  static func text(for track: PlayerTrack, index: Int) -> String {
    var parts = [name(for: track, index: index)]
    if track.title == nil, !track.codec.isEmpty, track.codec != "unknown" { parts.append(track.codec.uppercased()) }
    if track.isForced { parts.append("强制") }
    if track.isExternal { parts.append("外挂") }
    return parts.joined(separator: " · ")
  }

  /// 不带编码和标记的名字：片源写的标题，没写时用语言，都没有时按次序命名。
  static func name(for track: PlayerTrack, index: Int) -> String {
    track.title ?? languageName(track.language) ?? "轨道 \(index + 1)"
  }

  /// 先按完整标识取本地化名：中文系统下 zh-Hans / zh-Hant 分别是「简体中文」「繁体中文」，
  /// 只按语言代码取会都变成「中文」，分不清简繁。
  static func languageName(_ language: String?) -> String? {
    guard let language = trimmedNonEmpty([language]) else { return nil }
    return Locale.current.localizedString(forIdentifier: language)
      ?? Locale.current.localizedString(forLanguageCode: language)
      ?? language
  }
}

import AetherEngine
import Combine
import Foundation
import XCTest

@testable import MoviePilot_TV

/// 播放器跟随的引擎发布值（状态、会话就绪、片长、首帧、跳转、解码方式、文件里的章节、缓冲百分比）的替身。
/// 测试里真实引擎打不开测试地址，读不到文件，也到不了就绪；替身和引擎一样用 `@Published`（赋值前发出新值），
/// 按引擎的赋值顺序发值，经 `AetherPlayer` 生产代码里的同一套订阅进入播放器，再由播放器的事件交给播放界面。
/// 需要界面在两步之间处理事件的，测试分步调用并在中间等待。
/// 真实引擎在 `load` 之后的下一轮主线程才开始载入新条目，在那之前发的值属于上一条目，播放器不收；
/// 每次触发载入后先 `waitUntilEngineTakesOver`，再发新条目的读数。
@MainActor
final class EngineSignalsStandIn {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published private(set) var state: PlaybackState = .idle
  @Published private(set) var isSessionReady = false
  @Published var startupProgress: StartupProgress?
  @Published var playbackPhase: PlaybackPhase = .idle
  let softwarePathEscalations = PassthroughSubject<SoftwarePathEscalationEvent, Never>()
  @Published var attachmentReadState: AttachmentReadState = .notApplicable
  /// 片长（秒）。引擎每次载入先归零，读到文件后再报。
  @Published var duration: Double = 0
  /// 首帧已经可以显示。引擎每次载入与会话就绪一起复位。
  @Published var hasFirstFrame = false
  @Published var isSeeking = false
  @Published private(set) var videoRoute: VideoRoute = .none
  @Published var maxSupportedRate: Float = 2
  @Published var playbackRate: Float = 1
  @Published var upscale = AetherPlayer.Upscale(lineArt: nil, disabled: false)
  @Published var activeAudioTrackIndex: Int?
  @Published private(set) var mediaChapters: [ServerChapter] = []
  @Published var discChapters: [ServerChapter] = []
  @Published var discScan: DiscScanReport?
  @Published var discTitles: [PlayerDiscTitle] = []
  @Published var selectedDiscTitleID: Int?
  /// 缓冲百分比。缓冲中 `isBuffering` 和时钟都不变，控制条的圆环只靠这个发布值刷新。
  @Published var rebufferProgress: RebufferProgress?
  @Published var subtitleTracks: [TrackInfo] = []
  @Published var subtitleCues: [SubtitleCue] = []
  @Published var sidecarASSHeader: String?
  @Published var fontAttachments: [FontAttachment] = []
  @Published var activeSubtitleTrackIndex: Int?

  private(set) var requestedAutoplay: Bool?
  private(set) var requestedLineArt: LineArtSettings?
  private(set) var requestedForwardBufferSegments: [Int?] = []

  /// 只替代打开媒体文件这一步，就绪时机、片长和首帧仍由用例分别发布。
  func openStream(_ options: LoadOptions) async throws {
    requestedAutoplay = options.autoplay
    requestedLineArt = options.upscaleScaler == .lineArt ? options.lineArt : nil
    requestedForwardBufferSegments.append(options.forwardBufferSegments)
    // 上一段已经就绪也要等新一次发布，避免载入完成时提前确认新段的轨道。
    for await ready in $isSessionReady.dropFirst().values where ready { return }
    try Task.checkCancellation()
  }

  var signals: AetherPlayer.EngineSignals {
    AetherPlayer.EngineSignals(
      state: $state.eraseToAnyPublisher(), isSessionReady: $isSessionReady.eraseToAnyPublisher(),
      startupProgress: $startupProgress.eraseToAnyPublisher(),
      playbackPhase: $playbackPhase.eraseToAnyPublisher(),
      softwarePathEscalations: softwarePathEscalations.eraseToAnyPublisher(),
      attachmentReadState: $attachmentReadState.eraseToAnyPublisher(),
      duration: $duration.eraseToAnyPublisher(), hasFirstFrame: $hasFirstFrame.eraseToAnyPublisher(),
      isSeeking: $isSeeking.eraseToAnyPublisher(), videoRoute: $videoRoute.eraseToAnyPublisher(),
      maxSupportedRate: $maxSupportedRate.eraseToAnyPublisher(), playbackRate: $playbackRate.eraseToAnyPublisher(),
      upscale: $upscale.eraseToAnyPublisher(),
      activeAudioTrackIndex: $activeAudioTrackIndex.eraseToAnyPublisher(),
      mediaChapters: $mediaChapters.eraseToAnyPublisher(),
      discChapters: $discChapters.eraseToAnyPublisher(), discTitles: $discTitles.eraseToAnyPublisher(),
      discScan: $discScan.eraseToAnyPublisher(),
      selectedDiscTitleID: $selectedDiscTitleID.eraseToAnyPublisher(), rebufferProgress: $rebufferProgress.eraseToAnyPublisher(),
      subtitleTracks: $subtitleTracks.eraseToAnyPublisher(), subtitleCues: $subtitleCues.eraseToAnyPublisher(),
      sidecarASSHeader: $sidecarASSHeader.eraseToAnyPublisher(), fontAttachments: $fontAttachments.eraseToAnyPublisher(),
      activeSubtitleTrackIndex: $activeSubtitleTrackIndex.eraseToAnyPublisher())
  }

  /// 首次起播（自动播放）：定下解码方式并发布换算好的章节，会话就绪，然后开始播放。
  func finishReading(chapters: [ServerChapter], route: VideoRoute = .loopback) {
    settleRoute(chapters: chapters, route: route)
    isSessionReady = true
    state = .playing
  }

  /// 只发一次播放状态，不动会话就绪：引擎接手前上一条目又报了一次状态，或引擎接手后、就绪前用户按了暂停。
  func publishTransport(_ next: PlaybackState) {
    state = next
  }

  /// 等 `player` 把这次载入交给引擎（最多 2 秒）。真实引擎在下一轮主线程才开始载入：先停掉上一条目、复位读数，
  /// 之后发的才属于新条目。替身同步发值，所以每次触发载入后要先等这一步，再发新条目的读数。
  func waitUntilEngineTakesOver(_ player: AetherPlayer) async throws {
    for _ in 0..<200 where !player.isHandedToEngineForTesting {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(player.isHandedToEngineForTesting, "这次载入没有交给引擎")
  }

  /// 定下解码方式：`playbackBackend` 的 didSet 先改 `videoRoute`，再把章节换算到这条时间轴上重新发布。
  func settleRoute(chapters: [ServerChapter], route: VideoRoute = .loopback) {
    videoRoute = route
    publishChapters(chapters)
  }

  /// 定下解码方式后重新发布章节：软件解码的时钟按第一帧定下零点，时间轴随之换算。
  /// 没有名字的章节按引擎的给法传空字符串，经生产代码的 `AetherPlayer.fileChapter` 换成播放器的章节。
  func publishChapters(_ chapters: [ServerChapter]) {
    mediaChapters = chapters.map { AetherPlayer.fileChapter(name: $0.name ?? "", startSeconds: $0.startSeconds) }
  }

  /// 回前台重建（URL 片源重新 `load`）：`stopInternal` 让会话不就绪、解码方式回到 `.none`，
  /// `loadSession` 再把状态设成载入中、清空章节。
  func beginReloadAfterBackgroundTeardown() {
    isSessionReady = false
    videoRoute = .none
    state = .loading
    mediaChapters = []
  }

  /// AVPlayer 已经就绪，仍在等首段，尚未发布 playing。
  func becomeReadyWhileLoading() {
    state = .loading
    isSessionReady = true
  }

  /// 暂停方式载入（回前台时原本暂停着）：会话就绪时状态直接落到 `.paused`，这时解码方式还没定下，
  /// 要等载入返回后 `settleRoute` 才重新发布章节。
  func becomeReadyPaused() {
    isSessionReady = true
    state = .paused
  }

  /// 播放中暂停：状态落到 `.paused`，用于验证播放器与播放界面的暂停状态同步。
  func pause() {
    state = .paused
  }

  /// 换音轨等内部重建（`stopInternal` 不清章节）：进入 `.loading`，会话不就绪、解码方式回到 `.none`、激活音轨清空。
  func beginAudioReload() {
    state = .loading
    isSessionReady = false
    videoRoute = .none
    activeAudioTrackIndex = nil
  }

  /// 换音轨等内部重建（`stopInternal` 不清章节）：会话不就绪、解码方式回到 `.none`，章节留着上次的。
  func beginReopenKeepingChapters() {
    isSessionReady = false
    videoRoute = .none
  }

  /// 内部重建完成：定下解码方式（章节可能换算到新的时间轴），会话就绪，接着播放。
  func finishReopen(chapters: [ServerChapter]) {
    settleRoute(chapters: chapters)
    isSessionReady = true
    state = .playing
  }
}

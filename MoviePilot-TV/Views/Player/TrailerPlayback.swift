import AVFoundation
import Combine
import Foundation
import Observation

/// 预告片只有本次播放的文件。不给播放器传正片条目的连接、编号或写回权限。
@MainActor
final class TrailerConnection: MediaServerConnection {
  nonisolated deinit {}

  let cacheIdentity = UUID()
  let reportingIdentity = PlaybackReportingIdentity(server: URL(string: "moviepilot-tv://trailer")!, userID: "")
  let serverName: String
  let capabilities: ConnectionCapabilities = []
  let additionalPartsCache: AdditionalPartsCachePolicy = .independent
  let filePreparation: PlaybackFilePreparation = .itemOnly
  let usesUserData = false
  let captions: TrailerCaptions?

  init(origin: TrailerPlan.Origin) {
    switch origin {
    case .local:
      serverName = "媒体库"
      captions = nil
    #if MPTV_YOUTUBE_IN_APP
    case .youtube:
      serverName = "YouTube"
      captions = TrailerCaptions()
    #endif
    }
  }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? { nil }
  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem] { [] }
  func searchItems(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> ServerItemSearch {
    ServerItemSearch()
  }
  func episodes(seriesID: String) async throws -> ServerEpisodeRead { throw PlaybackError.notFound }
  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions { throw PlaybackError.notFound }
  func report(_ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices) async throws {}
  func finish(_ ending: PlaybackEnd) async {}
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {}
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}

extension TrailerPlan {
  func prepare(_ route: PlaybackRoute, origin: Origin) -> PreparedPlayback {
    let connection = TrailerConnection(origin: origin)
    let title = request.mediaTitle.map { "\($0) · \(self.title)" } ?? self.title
    let item = ServerMediaItem(id: id.uuidString, kind: .video, name: title, overview: request.overview)
    let source = ServerMediaSource(id: item.id, name: self.title, runtimeSeconds: origin.duration)
    let version = PlaybackVersion(item: item, sources: [source],
      choice: .init(index: 0, role: .extra, reason: .serverOrder), preference: .automatic, firstFile: .primary)
    let stream = PreparedStream(version: version, reporting: .independent(sessionID: nil, capabilities: []),
      primary: route, fallbacks: [])
    return PreparedPlayback(connection: connection, stream: stream)
  }
}

extension MediaSession {
  var trailerCaptions: TrailerCaptions? { (session.connection as? TrailerConnection)?.captions }
  var overlayCaptions: TrailerCaptions? {
    guard let trailerCaptions, !trailerCaptions.usesNative else { return nil }
    return trailerCaptions
  }
  var showsSubtitleButton: Bool {
    if let overlayCaptions { return overlayCaptions.label != nil }
    return playbackState.showsSubtitleButton
  }
  var subtitleAdjustment: PlaybackAdjustmentSupplement? {
    guard trailerCaptions != nil else { return enginePlayer.subtitleTracks.isEmpty ? nil : .subtitleOffset }
    guard overlayCaptions?.label != nil else { return nil }
    // YouTube 文字已完整取回，提前显示不需要额外预读视频。
    var adjustment = PlaybackAdjustmentSupplement.subtitleOffset
    adjustment.advanceWarning = nil
    return adjustment
  }
}

/// 字幕与视频并行加载。HLS 字幕由 AVPlayerLayer 直接绘制，和应用内文字层只能显示其中一个。
@MainActor @Observable
final class TrailerCaptions {
  nonisolated deinit {}

  private enum Source: Equatable {
    case loading, text(String), waitingForNative, native
  }
  private var source: Source = .loading
  private let presentation = SubtitlePresentation()
  private var mode: TrackSettings.Mode = .on
  private var manual: Bool?
  var enabled: Bool {
    get { manual ?? (mode == .on) }
    set { manual = newValue }
  }
  var label: String? {
    if case .text(let label) = source { return label }
    return nil
  }
  var usesNative: Bool { source == .native }
  var snapshot: SubtitleSnapshot? { enabled ? presentation.snapshot : nil }

  @ObservationIgnored private var observations: [AnyCancellable] = []
  @ObservationIgnored private(set) var loading: Task<Void, Never>?
  @ObservationIgnored private(set) weak var item: AVPlayerItem?
  @ObservationIgnored private var suppressed: AVPlayerItemLegibleOutput?
  @ObservationIgnored private var rendersNative = false

  func setDelay(_ seconds: Double) {
    presentation.delay = seconds
  }

  /// 系统可能在 readyToPlay 后自行选轨。屏蔽当前条目的原生绘制也覆盖晚到的字幕轨。
  func attach(to next: AVPlayerItem?) {
    if let suppressed, let item { item.remove(suppressed) }
    suppressed = nil
    item = next
    guard let next, !rendersNative else { return }
    let output = AVPlayerItemLegibleOutput()
    output.suppressesPlayerRendering = true
    next.add(output)
    suppressed = output
  }

  private func updateNative(on player: AetherPlayer) {
    if !usesNative, player.loadReturnedAt != nil, !player.subtitleTracks.isEmpty {
      let needsForced = mode == .forcedOnly && manual == nil && player.subtitleTracks.contains(where: \.isForced)
      if source == .waitingForNative || needsForced {
        source = .native
        presentation.reset()
        player.selectNativeTrailerSubtitle()
      }
    }
    let render = usesNative && player.subtitleMode != .off && player.selectedSubtitleTrackID != nil
    if rendersNative != render {
      rendersNative = render
      attach(to: item)
    }
  }

  #if MPTV_YOUTUBE_IN_APP
  func start(_ stream: YouTubeTrailerResolver.Stream, session: PlaybackSession) {
    let player = session.makePlayer()
    let settings = session.trackSettings
    mode = settings.mode
    let scope = session.scope
    observations = [
      player.bindTrailerCaptions(self),
      player.observePosition { [weak self] time in
        if time.isFinite { self?.presentation.update(time: time) }
      },
      player.observe { [weak self, weak player] event, _ in
        guard let self, let player else { return }
        switch event {
        case .updated, .tracksConfirmed: self.updateNative(on: player)
        default: break
        }
      },
    ]
    loading = Task { [weak self, weak player] in
      let result = await stream.loadCaptions(settings.subtitle)
      guard let self, let player, scope.canContinue, !usesNative else { return }
      switch result {
      case .loaded(let label, let cues):
        presentation.update(cues: cues)
        source = .text(label)
      case .unavailable, .failed:
        if case .failed = result { Logger.warning("[Trailer] YouTube 字幕不可用，尝试片源字幕") }
        source = .waitingForNative
      }
      updateNative(on: player)
    }
  }
  #endif

  func stop() {
    observations.removeAll()
    loading?.cancel()
    attach(to: nil)
    presentation.reset()
  }
}

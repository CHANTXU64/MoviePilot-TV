import AetherEngine
import Combine
import SwiftUI

nonisolated struct LiveTVAudioTrack: Identifiable, Equatable, Sendable {
  let id: Int
  let title: String
}

nonisolated enum LiveTVPlaybackEvent: Equatable, Sendable {
  /// 画面已经可以显示。
  case ready
  case paused(Bool)
  case audioTracks([LiveTVAudioTrack], selected: Int?)
  /// 播不下去了。`failure` 为 nil 时是直播源断开、需要重新连接。
  case stopped(PlaybackFailure?)
}

/// 直播播放器。只管把一条线路播出来，重试、换线路由 `LiveTVPlayerModel` 决定。
@MainActor
protocol LiveTVPlayback: AnyObject {
  var onEvent: ((LiveTVPlaybackEvent) -> Void)? { get set }
  /// 正在出声但没有画面，比如广播频道。
  var isPlayingWithoutPicture: Bool { get }
  /// 停掉正在播的画面和声音，等下一次 `load`。
  func clear()
  func load(_ lease: LiveTVLease, audioTrackID: Int?)
  func play()
  func pause()
  func stop()
}

/// 用 AetherEngine 播直播。m3u8 由引擎按内容认出来并走直播读取，不用自己区分地址。
@MainActor
final class LiveTVEnginePlayback: LiveTVPlayback {
  nonisolated deinit {}

  var onEvent: ((LiveTVPlaybackEvent) -> Void)?
  let engine: AetherEngine?

  private var subscriptions: Set<AnyCancellable> = []
  private var loadTask: Task<Void, Never>?
  /// 每次载入加一。引擎的信号放到下一轮主线程处理，那时可能已经换了台，旧的要丢掉。
  private var generation = 0
  /// 这次载入已经交给引擎。在那之前收到的还是上一个频道的信号。
  private var isHandedToEngine = false

  init() {
    do {
      engine = try AetherEngine()
    } catch {
      Logger.error("[直播] 播放器初始化失败: \(error)")
      engine = nil
    }
    guard let engine else { return }
    // 和点播播放器一样：停止时交还音频会话，起播前由引擎激活。
    engine.deactivatesAudioSessionOnStop = true
    engine.nativeAudioSessionActivationEnabled = true
    // 直播源断开的通知不会重发，第一次载入之前就要订阅。
    receive(engine.liveSourceReset) { $0.post(.stopped(nil)) }
    receive(engine.$state) { $0.stateDidChange() }
    receive(engine.$hasFirstFrameReadyForDisplay) { $0.stateDidChange() }
    receive(engine.$isAwaitingDisplaySwitch) { $0.stateDidChange() }
    receive(engine.$audioTracks) { $0.audioTracksDidChange() }
    receive(engine.$activeAudioTrackIndex) { $0.audioTracksDidChange() }
  }

  /// 引擎在赋值前发出新值，等到下一轮再读引擎的当前状态。
  private func receive<P: Publisher>(
    _ publisher: P, _ handle: @escaping @MainActor (LiveTVEnginePlayback) -> Void
  ) where P.Failure == Never {
    publisher.sink { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isHandedToEngine else { return }
        let generation = self.generation
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == generation else { return }
          handle(self)
        }
      }
    }
    .store(in: &subscriptions)
  }

  private func post(_ event: LiveTVPlaybackEvent) { onEvent?(event) }

  private func stateDidChange() {
    guard let engine else { return }
    switch engine.state {
    case .playing, .paused, .seeking:
      post(.paused(engine.state == .paused))
      if engine.hasFirstFrameReadyForDisplay, !engine.isAwaitingDisplaySwitch { post(.ready) }
    case .error(let message):
      post(.stopped(Self.failure(engine.errorInfo, message: message)))
    case .ended:
      post(.stopped(nil))
    case .idle, .loading:
      break
    }
  }

  private func audioTracksDidChange() {
    guard let engine else { return }
    let tracks = engine.audioTracks.enumerated().map { index, track in
      let language = track.language.flatMap { $0 == "und" ? nil : Locale(identifier: "zh_CN").localizedString(forIdentifier: $0) }
      return LiveTVAudioTrack(id: track.id, title: language.map { "\(index + 1)：\($0)" } ?? "音轨 \(index + 1)")
    }
    post(.audioTracks(tracks, selected: engine.activeAudioTrackIndex))
  }

  private static func failure(_ info: PlaybackErrorInfo?, message: String) -> PlaybackFailure {
    PlaybackFailure(
      kind: info?.kind.rawValue, underlyingDomain: info?.underlyingDomain, underlyingCode: info?.underlyingCode,
      ffmpegErrorCode: info?.ffmpegErrorCode, message: info?.message ?? message)
  }

  var isPlayingWithoutPicture: Bool {
    guard let engine, isHandedToEngine else { return false }
    return engine.state == .playing && !engine.hasFirstFrameReadyForDisplay && !engine.isAwaitingDisplaySwitch
      && !engine.audioTracks.isEmpty && engine.sourceVideoWidth == 0
  }

  func clear() {
    generation += 1
    isHandedToEngine = false
    loadTask?.cancel()
    // 新频道接上之前引擎还留着旧的，不先暂停会一直有声音。
    engine?.pause()
    engine?.prepareForItemReplacement()
  }

  func load(_ lease: LiveTVLease, audioTrackID: Int?) {
    clear()
    guard let engine else {
      let failure = PlaybackFailure(
        kind: PlaybackFailureMessage.initializationKind, message: "AetherEngine init failed")
      DispatchQueue.main.async { self.post(.stopped(failure)) }
      return
    }
    let options = LoadOptions(
      httpHeaders: lease.headers,
      matchContentEnabled: DisplayModeGate.currentDisplay?.isDisplayCriteriaMatchingEnabled ?? true,
      audioBridgeMode: PlaybackPreferences.losslessSurroundAudio ? .lossless : .surroundCompat,
      isLive: true)
    let generation = generation
    loadTask = Task {
      guard !Task.isCancelled else { return }
      isHandedToEngine = true
      do {
        try await engine.load(url: lease.url, options: options, audioSourceStreamIndex: audioTrackID.map(Int32.init))
      } catch is CancellationError {
        // 被新的载入取代，不是失败。
      } catch {
        guard self.generation == generation else { return }
        post(.stopped(Self.failure(engine.errorInfo, message: String(describing: error))))
      }
    }
  }

  func play() { engine?.play() }
  func pause() { engine?.pause() }

  func stop() {
    generation += 1
    isHandedToEngine = false
    loadTask?.cancel()
    loadTask = nil
    engine?.stop()
  }
}

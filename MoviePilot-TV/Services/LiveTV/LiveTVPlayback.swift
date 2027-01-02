import AetherEngine
import Combine
import SwiftUI

nonisolated struct LiveTVAudioTrack: Identifiable, Equatable, Sendable {
  let id: Int
  let title: String
}

/// 直播能往回倒多少，都按整秒算。
nonisolated struct LiveTVTimeshift: Equatable, Sendable {
  /// 画面比直播晚多少秒。
  let behind: TimeInterval
  /// 最多能倒回多少秒。
  let depth: TimeInterval
}

nonisolated enum LiveTVPlaybackEvent: Equatable, Sendable {
  /// 画面已经可以显示。
  case ready
  case paused(Bool)
  case audioTracks([LiveTVAudioTrack], selected: Int?)
  case timeshift(LiveTVTimeshift?)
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
  /// 不重新连接就换音轨，位置和能倒回的范围都不变。返回 false 时要重新载入才能换。
  func switchAudio(to id: Int) -> Bool
  func play()
  func pause()
  /// 跳到比直播晚这么多秒的地方，0 是回到直播。
  func seek(behindLive seconds: TimeInterval) async
  func stop()
}

/// 用 AetherEngine 播直播。m3u8 由引擎按内容认出来并走直播读取，不用自己区分地址。
@MainActor
final class LiveTVEnginePlayback: LiveTVPlayback {
  private var registeredSecrets: [String] = []
  nonisolated deinit { PlaybackEngineLog.unregister(registeredSecrets) }

  var onEvent: ((LiveTVPlaybackEvent) -> Void)?
  let engine = AetherEngine()

  private var subscriptions: Set<AnyCancellable> = []
  private var loadTask: Task<Void, Never>?
  /// 每次载入加一。引擎的信号放到下一轮主线程处理，那时可能已经换了台，旧的要丢掉。
  private var generation = 0
  /// 这次载入已经交给引擎。在那之前收到的还是上一个频道的信号。
  private var isHandedToEngine = false
  private var timeshift: LiveTVTimeshift?

  init() {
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
    // 引擎每次先更新能倒回的范围，最后才更新这个。
    receive(engine.clock.$behindLiveSeconds) { $0.timeshiftDidChange() }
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
    switch engine.state {
    case .playing, .paused, .seeking:
      if engine.state != .seeking { post(.paused(engine.state == .paused)) }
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
    let tracks = engine.audioTracks.enumerated().map { index, track in
      let language = track.language.flatMap { $0 == "und" ? nil : Locale(identifier: "zh_CN").localizedString(forIdentifier: $0) }
      return LiveTVAudioTrack(id: track.id, title: language.map { "\(index + 1)：\($0)" } ?? "音轨 \(index + 1)")
    }
    post(.audioTracks(tracks, selected: engine.activeAudioTrackIndex))
  }

  /// 引擎一秒更新好几次，整秒变了才通知。
  private func timeshiftDidChange() {
    let clock = engine.clock
    let next = clock.seekableLiveRange.map {
      LiveTVTimeshift(
        behind: clock.isAtLiveEdge ? 0 : clock.behindLiveSeconds.rounded(),
        depth: ($0.upperBound - $0.lowerBound).rounded(.down))
    }
    guard next != timeshift else { return }
    timeshift = next
    post(.timeshift(next))
  }

  private static func failure(_ info: PlaybackErrorInfo?, message: String) -> PlaybackFailure {
    PlaybackFailure(
      kind: info?.kind.rawValue, underlyingDomain: info?.underlyingDomain, underlyingCode: info?.underlyingCode,
      ffmpegErrorCode: info?.ffmpegErrorCode, message: info?.message ?? message)
  }

  var isPlayingWithoutPicture: Bool {
    guard isHandedToEngine else { return false }
    return engine.state == .playing && !engine.hasFirstFrameReadyForDisplay && !engine.isAwaitingDisplaySwitch
      && !engine.audioTracks.isEmpty && engine.sourceVideoWidth == 0
  }

  func clear() {
    generation += 1
    isHandedToEngine = false
    timeshift = nil
    loadTask?.cancel()
    // 新频道接上之前引擎还留着旧的，不先暂停会一直有声音。
    engine.pause()
    // 等待下一次开流时旧条目仍在引擎里，日志继续遮盖它的地址和凭据。
    engine.prepareForItemReplacement()
  }

  func load(_ lease: LiveTVLease, audioTrackID: Int?) {
    clear()
    // IPTV 账号和口令也可能是路径的一部分。
    let previous = registeredSecrets
    registeredSecrets = PlaybackEngineLog.register(
      secretsIn: PlaybackPayload(media: .url(lease.url), headers: lease.headers), routeKind: .mediaServer, redactPath: true)
    PlaybackEngineLog.unregister(previous)
    // 一些频道提供的是完整的 MP4 文件，索引可能在文件尾，必须允许播放器做 Range 定位。
    let isLive = lease.url.pathExtension.lowercased() != "mp4"
    var options = LoadOptions(
      httpHeaders: lease.headers,
      matchContentEnabled: DisplayModeGate.matchContentEnabled,
      audioBridgeMode: PlaybackPreferences.losslessSurroundAudio ? .lossless : .surroundCompat,
      isLive: isLive,
      dvrWindowSeconds: isLive ? LiveTVRail.window : 0)
    options.nativeVideoFrameRecovery = PlaybackTuning.read().nativeVideoFrameRecovery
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

  func switchAudio(to id: Int) -> Bool {
    guard isHandedToEngine, engine.switchesAudioInPlace else { return false }
    engine.selectAudioTrack(index: id)
    return true
  }

  func play() { engine.play() }
  func pause() { engine.pause() }

  func seek(behindLive seconds: TimeInterval) async {
    guard let range = engine.clock.seekableLiveRange else { return }
    if seconds < 2 {
      await engine.seekToLiveEdge()
    } else {
      await engine.seek(to: max(range.lowerBound, range.upperBound - seconds))
    }
    timeshiftDidChange()
  }

  func stop() {
    generation += 1
    isHandedToEngine = false
    loadTask?.cancel()
    loadTask = nil
    engine.stop()
    PlaybackEngineLog.unregister(registeredSecrets)
    registeredSecrets = []
  }
}

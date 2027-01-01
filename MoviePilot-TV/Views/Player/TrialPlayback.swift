import AetherEngine
import SwiftUI

/// 一次试看拥有一个独立播放器。所有跳过都通过一次受控重载完成，不在同步读锁上发 seek。
@MainActor
@Observable
final class TrialPlayback {
  enum State: Equatable {
    case opening, playing, waiting, verifying, ended, failed
  }

  let player = AetherPlayer()
  private var stream: TrialStream
  private let selection: TrackSelectionPolicy
  private var reopening: (anchor: Int64, settings: AetherPlayer.RestartSettings)?
  private var lastResumeMS: Int64?
  private var prebufferSeconds = 3
  private var duration: Double = 0
  private var registeredSecrets: [String] = []
  private(set) var state = State.opening
  private var pausedSince: ContinuousClock.Instant?
  var paused: Bool { pausedSince != nil }
  private(set) var budget = TrialSkipBudget()
  private(set) var attempts = 0
  private var lastPicture: Int64?
  private var lastAdvance = ContinuousClock.now
  private var heldForGap = false
  private var probeWait: ProtectedVideoReader.TrialWait?
  private(set) var renewalRetry: ContinuousClock.Instant?
  private var relocationWait: ProtectedVideoReader.TrialWait? {
    guard !stopped, player.trialRead == nil, let wait = probeWait ?? player.trialWait,
      wait.reason.isRelocation else { return nil }
    return wait
  }
  var waitingForNetwork: Bool { (probeWait ?? player.trialWait)?.reason == .network }
  var transferOffset: Int64? { relocationWait?.offset }
  var relocation: ProtectedVideoReader.TrialWait.Reason? {
    relocationWait?.reason ?? (renewalRetry == nil ? nil : .moving)
  }
  var nextOffset: Int64? { probeWait?.offset ?? player.nextTrialOffset }

  func deferRenewalForTransfer() {
    guard !stopped, player.trialRead == nil else { return }
    renewalRetry = .now.advanced(by: .seconds(5))
  }

  func useTrialFile(_ read: @escaping ProtectedVideoReader.TrialRead) {
    guard !stopped else { return }
    renewalRetry = nil
    player.trialRenewal = nil
    player.trialRead = read
  }
  private var attemptedOffsets = Set<Int64>()
  private var stopped = false
  private var running = false

  init(stream: TrialStream, trackStore: TrackMemoryStore = .disabled) {
    self.stream = stream
    // 只读取当前账号的默认设置。试看文件不绑定正式片源，也不写回作品的选轨记忆。
    selection = TrackSelectionPolicy(settings: trackStore.settings)
  }

  var waitingForTransfer: Bool {
    guard !paused, !stopped, player.trialRead == nil else { return false }
    return state == .waiting || (state == .opening && !player.hasFirstFrame && player.trialWait != nil)
  }

  var surface: some View {
    GeometryReader { [self] geometry in
      AetherVideoPlayerView(player: player, layout: .init(videoSize: player.videoSize, viewportSize: geometry.size))
        .opacity(state == .playing || state == .waiting ? 1 : 0)
    }
  }

  func renew(_ next: TrialStream) throws {
    guard !stopped, player.trialRead == nil, next.size == stream.size, next.sourceID == stream.sourceID,
      next.endpoint == stream.endpoint, next.videoStreamIndex == stream.videoStreamIndex else {
      throw CancellationError()
    }
    stream = next
    renewalRetry = nil
    guard running else { return }
    registeredSecrets += PlaybackEngineLog.register(secretsIn: next.payload, routeKind: .moviePilotProxy)
    player.updateRequestHeaders(["X-Trial-Ticket": next.ticket])
  }

  /// 缓冲快耗尽时尽早释放回环请求。有余量时保留短暂停的缓冲，但同一位置最多挂起 30 秒。
  static func shouldReleasePausedLoopback(_ wait: ProtectedVideoReader.TrialWait,
    pausedSince: ContinuousClock.Instant, bufferedSeconds: Double, now: ContinuousClock.Instant = .now) -> Bool {
    let nearGap = bufferedSeconds < 0.5 && max(pausedSince, wait.began).duration(to: now) >= .seconds(6)
    return nearGap || max(pausedSince, wait.blockedSince).duration(to: now) >= .seconds(30)
  }

  func setPaused(_ value: Bool) {
    guard value != paused, !stopped else { return }
    pausedSince = value ? .now : nil
    lastPicture = nil
    if value { player.pause() }
    else if state != .verifying, !heldForGap, probeWait == nil { player.play() }
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    player.trialRenewal = nil
    player.stop()
    player.trialRead = nil
  }

  func run() async {
    guard !running, !stopped else { return }
    running = true
    registeredSecrets += PlaybackEngineLog.register(secretsIn: stream.payload, routeKind: .moviePilotProxy)
    defer {
      if !stopped { stop() }
      PlaybackEngineLog.unregister(registeredSecrets)
      registeredSecrets.removeAll()
    }
    player.load(stream.payload, startTime: nil, selection: selection, autoplay: !paused)
    do {
      while !stopped {
        try await Task.sleep(for: .milliseconds(100))
        guard !stopped else { break }
        if player.status == .failed { state = .failed; return }
        if player.status == .ended { state = .ended; return }
        if !player.hasFirstFrame {
          if let wait = player.trialWait, player.trialRead == nil || wait.reason == .network {
            let elapsed = wait.began.duration(to: .now)
            if let reopening, elapsed >= .seconds(6) {
              // 重开时解封装可能需要另一片，始终回到上一次真实出画的位置。
              try await waitOutsidePlayer(at: wait.offset, anchor: reopening.anchor, settings: reopening.settings)
            } else if !paused, reopening == nil, relocation == nil,
              wait.reason == .pending || wait.reason == .network, elapsed > .seconds(12) {
              state = .failed
              return
            }
          }
          continue
        }
        if player.duration.isFinite, player.duration > 0 { duration = player.duration }
        if state == .opening {
          reopening = nil
          state = .playing
        }
        guard !player.isSeeking else { lastPicture = nil; continue }
        guard let clock = player.trialClock else { continue }
        let picture = Int64((clock.picture * 1000).rounded(.down))
        if let pausedSince {
          // 暂停不会取消 AVPlayer 的回环分段请求。缺口处及时退役旧载入，保留暂停和音轨选择。
          if player.trialVideoRoute == .loopback, let wait = player.trialWait,
            player.trialRead == nil || wait.reason == .network, picture > 0,
            Self.shouldReleasePausedLoopback(wait, pausedSince: pausedSince, bufferedSeconds: clock.buffered - clock.picture) {
            try await waitOutsidePlayer(at: wait.offset, anchor: picture, settings: player.restartSettings)
          }
          continue
        }
        if let previous = lastPicture, picture > previous {
          if picture - previous < 1000 { budget.advance(by: picture - previous) }
          lastAdvance = .now
        } else if lastPicture == nil { lastAdvance = .now }
        lastPicture = picture

        guard let wait = player.trialWait else {
          if heldForGap { heldForGap = false; player.play() }
          state = .playing
          continue
        }
        // 软件路径耗尽帧后同步时钟仍会空走，bufferedPosition 也不会小于它。
        // 主读取明确缺块且缓冲到边界时先停钟，避免把没有画面的时间误计为已看。
        if !heldForGap, player.trialVideoRoute == .software, picture > 0,
          clock.buffered - clock.picture < 0.12 {
          heldForGap = true
          player.pause()
          continue
        }
        // 回环路径可能先给出静止首帧，AVPlayer 仍在准备开始播放。
        let stalled = picture > 0 && clock.buffered - clock.picture < 0.5
          && lastAdvance.duration(to: .now) >= .milliseconds(600)
        guard heldForGap || stalled else {
          state = .playing
          continue
        }
        state = .waiting
        if relocation == nil, wait.reason == .pending, budget.remainingMS > 0, !attemptedOffsets.contains(wait.offset) {
          try await consider(wait, bufferedMS: Int64((clock.buffered * 1000).rounded(.down)))
        } else if lastAdvance.duration(to: .now) >= (player.trialVideoRoute == .loopback ? .seconds(6) : .seconds(20)) {
          // 回环分段请求早于画面停止发出。先退出载入，避开 AVPlayer 对长期未完成分段的恢复。
          try await waitOutsidePlayer(at: wait.offset, anchor: picture, settings: player.restartSettings)
        }
      }
    } catch is CancellationError {
      return
    } catch {
      if !stopped, !Task.isCancelled { state = .failed }
    }
  }

  private func consider(_ wait: ProtectedVideoReader.TrialWait, bufferedMS: Int64) async throws {
    let generation = player.generation
    let audio = player.selectedAudioTrackID
    guard player.audioTracks.isEmpty || audio != nil else {
      attemptedOffsets.insert(wait.offset)
      return
    }
    let target = try? await stream.candidate(offset: wait.offset, bufferedMS: bufferedMS,
      audio: audio, limitMS: budget.remainingMS)
    try Task.checkCancellation()
    guard !stopped, !paused, player.generation == generation, player.trialWait == wait,
      player.selectedAudioTrackID == audio, !player.isSeeking, relocation == nil,
      player.trialRead == nil else { return }
    // 没有可用落点时，即使停钟前最后一帧刚刚呈现，同一处缺口也只查询一次。
    guard let target else {
      attemptedOffsets.insert(wait.offset)
      return
    }
    guard let clock = player.trialClock, let anchor = lastPicture,
      Int64((clock.picture * 1000).rounded(.down)) == anchor else { return }
    attemptedOffsets.insert(wait.offset)
    guard budget.allows(from: anchor, to: target) else { return }
    let settings = player.restartSettings
    attempts += 1
    heldForGap = false
    state = .verifying
    player.setTrialMuted(true)
    player.load(stream.payload, startTime: Double(target) / 1000, selection: selection, restarting: settings)
    let started = ContinuousClock.now
    while started.duration(to: .now) < .seconds(8) {
      try await Task.sleep(for: .milliseconds(50))
      guard !stopped else { return }
      if paused || player.status == .failed || player.status == .ended || player.trialWait?.offset == wait.offset { break }
      guard player.isPlaybackReady, !player.isSeeking, player.didConfirmInitialTracks,
        player.selectedAudioTrackID == audio, let clock = player.trialClock else { continue }
      let landed = Int64((clock.picture * 1000).rounded(.up))
      guard landed >= target else { continue }
      guard budget.commit(from: anchor, to: landed) else { break }
      lastPicture = landed
      lastAdvance = .now
      state = .playing
      player.setTrialMuted(false)
      return
    }
    try await waitOutsidePlayer(at: wait.offset, anchor: anchor, settings: settings)
  }

  /// 单字节探测可能恰好遇到提前续期。已换票时直接重读，否则和主读取共用一次续期。
  func probeDelay(at offset: Int64, minimum: Int64 = 1) async throws -> TimeInterval? {
    let observe: @MainActor @Sendable (ProtectedVideoReader.TrialWait.Reason) -> Void = { [weak self] reason in
      self?.probeWait = .init(reason: reason, offset: offset)
    }
    var challenged = false
    do {
      return try await TrialStream.retry { timeout in
        guard !stopped, !paused, player.trialRead == nil else { return nil }
        let sent = stream.ticket
        do {
          return try await stream.retryDelay(at: offset, minimum: minimum, timeout: timeout, onWait: observe)
        } catch let error as URLError where error.code == .userAuthenticationRequired && !challenged {
          try Task.checkCancellation()
          guard !stopped, player.trialRead == nil else { return nil }
          if stream.ticket == sent { await player.trialRenewal?(["X-Trial-Ticket": sent]) }
          try Task.checkCancellation()
          guard !stopped, player.trialRead == nil else { return nil }
          guard stream.ticket != sent else { throw error }
          challenged = true
          return try await stream.retryDelay(at: offset, minimum: minimum, timeout: timeout, onWait: observe)
        }
      }
    } catch {
      guard player.trialRead == nil else { return nil }
      throw error
    }
  }

  /// 按平均码率估算连续下载量，短时间反复断供时逐步增加。临近片尾只等剩下的字节。
  private func prebuffer(at offset: Int64, anchor: Int64) -> Int64 {
    if let previous = lastResumeMS, anchor >= previous, anchor - previous < 10_000 {
      prebufferSeconds = min(8, prebufferSeconds + 2)
    } else {
      prebufferSeconds = 3
    }
    lastResumeMS = anchor
    let bytes = duration > 0 ? Double(stream.size) / duration * Double(prebufferSeconds) : Double(1 << 20)
    return min(stream.size - offset, max(1, Int64(min(bytes.rounded(.up), Double(32 << 20)))))
  }

  private func waitOutsidePlayer(at offset: Int64, anchor: Int64, settings: AetherPlayer.RestartSettings) async throws {
    heldForGap = false
    let minimum = prebuffer(at: offset, anchor: anchor)
    probeWait = player.trialWait
    player.stop(keepsDisplayMode: true)
    state = .waiting
    lastPicture = nil
    defer { probeWait = nil }
    while !stopped {
      try Task.checkCancellation()
      if paused || (player.trialRead == nil && (probeWait?.retryAfter?.timeIntervalSinceNow ?? 0) > 0) {
        try await Task.sleep(for: .milliseconds(200))
        continue
      }
      if let read = player.trialRead, probeWait?.reason == .network {
        // 交接后只能从已授权的整理文件验证原断点，不能再使用已经退役的插件票据。
        do { _ = try await read(offset) }
        catch {
          guard DiscError.canRetryRead(error) else { throw error }
          try await Task.sleep(for: .seconds(1))
          continue
        }
      } else if let delay = try await probeDelay(at: offset, minimum: minimum), player.trialRead == nil {
        try await Task.sleep(for: .seconds(delay))
        continue
      }
      try Task.checkCancellation()
      guard !stopped else { return }
      guard !paused else { continue }
      reopening = (anchor, settings)
      state = .opening
      player.setTrialMuted(false)
      player.load(stream.payload, startTime: Double(anchor) / 1000, selection: selection,
        autoplay: !paused, restarting: settings)
      return
    }
  }
}

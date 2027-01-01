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
  private var registeredSecrets: [String] = []
  private(set) var state = State.opening
  private(set) var paused = false
  private(set) var budget = TrialSkipBudget()
  private(set) var attempts = 0
  private var lastPicture: Int64?
  private var lastAdvance = ContinuousClock.now
  private var heldForGap = false
  private var probeWait: ProtectedVideoReader.TrialWait?
  private(set) var renewalRetry: ContinuousClock.Instant?
  private var relocationWait: ProtectedVideoReader.TrialWait? {
    guard !stopped, player.trialRead == nil, let wait = probeWait ?? player.trialWait,
      wait.reason != .pending else { return nil }
    return wait
  }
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

  init(stream: TrialStream) {
    self.stream = stream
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

  func setPaused(_ value: Bool) {
    guard value != paused, !stopped else { return }
    paused = value
    lastPicture = nil
    if value { player.pause() }
    else if state != .verifying, !heldForGap { player.play() }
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
    player.load(stream.payload, startTime: nil, selection: .init(), autoplay: !paused)
    do {
      while !stopped {
        try await Task.sleep(for: .milliseconds(100))
        guard !stopped else { break }
        if player.status == .failed { state = .failed; return }
        if player.status == .ended { state = .ended; return }
        if !player.hasFirstFrame {
          if relocation == nil, let wait = player.trialWait, wait.reason == .pending,
            wait.began.duration(to: .now) > .seconds(12) {
            state = .failed
            return
          }
          continue
        }
        if state == .opening { state = .playing }
        guard !paused, !player.isSeeking else { lastPicture = nil; continue }
        guard let clock = player.trialClock else { continue }
        let picture = Int64((clock.picture * 1000).rounded(.down))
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
    player.load(stream.payload, startTime: Double(target) / 1000, selection: .init(), restarting: settings)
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
  func probeDelay(at offset: Int64) async throws -> TimeInterval? {
    let sent = stream.ticket
    let observe: @MainActor @Sendable (ProtectedVideoReader.TrialWait.Reason) -> Void = { [weak self] reason in
      self?.probeWait = .init(reason: reason, offset: offset, began: .now)
    }
    do {
      return try await stream.retryDelay(at: offset, onWait: observe)
    } catch let error as URLError where error.code == .userAuthenticationRequired {
      try Task.checkCancellation()
      guard !stopped, player.trialRead == nil else { return nil }
      if stream.ticket == sent { await player.trialRenewal?(["X-Trial-Ticket": sent]) }
      try Task.checkCancellation()
      guard !stopped, player.trialRead == nil else { return nil }
      guard stream.ticket != sent else { throw error }
      return try await stream.retryDelay(at: offset, onWait: observe)
    }
  }

  private func waitOutsidePlayer(at offset: Int64, anchor: Int64, settings: AetherPlayer.RestartSettings) async throws {
    heldForGap = false
    probeWait = player.trialWait
    player.stop(keepsDisplayMode: true)
    state = .waiting
    lastPicture = nil
    defer { probeWait = nil }
    while !stopped {
      try Task.checkCancellation()
      if paused {
        try await Task.sleep(for: .milliseconds(200))
        continue
      }
      var delay: TimeInterval?
      if player.trialRead == nil {
        do {
          delay = try await probeDelay(at: offset)
        } catch {
          guard player.trialRead != nil else { throw error }
        }
      }
      try Task.checkCancellation()
      guard !stopped else { return }
      if let delay, player.trialRead == nil {
        try await Task.sleep(for: .seconds(delay))
        continue
      }
      state = .opening
      player.setTrialMuted(false)
      player.load(stream.payload, startTime: Double(anchor) / 1000, selection: .init(),
        autoplay: !paused, restarting: settings)
      return
    }
  }
}

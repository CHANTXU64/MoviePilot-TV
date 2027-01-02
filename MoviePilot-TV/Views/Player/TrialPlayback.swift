import AetherEngine
import SwiftUI

/// 一次试看拥有一个独立播放器。所有跳过都通过一次受控重载完成，不在同步读锁上发 seek。
@MainActor
@Observable
final class TrialPlayback {
  nonisolated deinit {}
  enum State: Equatable {
    case opening, playing, waiting, verifying, ended, failed
  }

  let player = AetherPlayer()
  @ObservationIgnored var onPresentationChange: (() -> Void)?
  private var stream: TrialStream
  var fileSize: Int64 { stream.size }
  private let selection: TrackSelectionPolicy
  private var reopening: (anchor: Int64, settings: AetherPlayer.RestartSettings)?
  private var lastResumeMS: Int64?
  private static let maximumPrebufferSeconds = 8
  private var prebufferSeconds = 3
  private var duration: Double = 0
  private var quality = TrialPlaybackQuality()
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

  func deferRenewalForTransfer(expires: Date) {
    guard !stopped, player.trialRead == nil else { return }
    renewalRetry = .now.advanced(by: .seconds(5))
    player.trialTransferExpiry = expires
  }

  func useTrialFile(_ read: @escaping ProtectedVideoReader.TrialRead) {
    guard !stopped else { return }
    renewalRetry = nil
    player.trialTransferExpiry = nil
    player.trialRenewal = nil
    player.trialRead = read
  }

  private enum GapAttempt { case finished, retryWithNewTicket }
  enum GapAudioChoice: Equatable {
    case ready(Int?)
    case waitingForTracks
    case unavailable
  }

  /// 决定缺口查询要带哪条音轨。重开尚未重新确认轨道时沿用上次确认的音轨，
  /// 不把尚未发布的空轨道表误判为无音轨；首次从零开播仍交由插件核实全部音轨。
  static func gapAudio(
    openingAnchor: Int64?,
    reopenAudio: Int?,
    didConfirmInitialTracks: Bool,
    hasAudioTracks: Bool,
    selectedAudioTrackID: Int?
  ) -> GapAudioChoice {
    if let openingAnchor {
      if didConfirmInitialTracks {
        if let selectedAudioTrackID { return .ready(selectedAudioTrackID) }
        return hasAudioTracks ? .unavailable : .ready(nil)
      }
      if let reopenAudio { return .ready(reopenAudio) }
      return openingAnchor == 0 ? .ready(nil) : .waitingForTracks
    }
    if let selectedAudioTrackID { return .ready(selectedAudioTrackID) }
    return hasAudioTracks ? .unavailable : .ready(nil)
  }

  private var gapAttempts: [Int64: GapAttempt] = [:]
  private var gapRenewal: Task<Void, Never>?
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

  func renew(_ next: TrialStream) throws {
    guard !stopped, player.trialRead == nil, next.size == stream.size, next.sourceID == stream.sourceID,
      next.endpoint == stream.endpoint, next.videoStreamIndex == stream.videoStreamIndex else {
      throw CancellationError()
    }
    stream = next
    renewalRetry = nil
    player.trialTransferExpiry = nil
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
    quality.pause(value)
    pausedSince = value ? .now : nil
    onPresentationChange?()
    lastPicture = nil
    if value { player.pause() }
    else if state != .verifying, !heldForGap, probeWait == nil { player.play() }
  }

  func stop(failed: Bool = false) {
    guard !stopped else { return }
    if failed { state = .failed }
    stopped = true
    gapRenewal?.cancel()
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
      quality.finish(ended: state == .ended, failed: state == .failed, duration: duration, budget: budget)
      PlaybackEngineLog.unregister(registeredSecrets)
      registeredSecrets.removeAll()
    }
    player.load(stream.payload, startTime: nil, selection: selection, autoplay: !paused)
    do {
      while !stopped {
        onPresentationChange?()
        try await Task.sleep(for: .milliseconds(100))
        guard !stopped else { break }
        if player.status == .failed { state = .failed; return }
        if player.status == .ended { state = .ended; return }
        if !player.hasFirstFrame {
          if let wait = player.trialWait, player.trialRead == nil || wait.reason == .network {
            let elapsed = wait.began.duration(to: .now)
            let openingAnchor = reopening?.anchor ?? 0
            let audioChoice = Self.gapAudio(
              openingAnchor: openingAnchor,
              reopenAudio: reopening?.settings.audioTrackID,
              didConfirmInitialTracks: player.didConfirmInitialTracks,
              hasAudioTracks: !player.audioTracks.isEmpty,
              selectedAudioTrackID: player.selectedAudioTrackID
            )
            if let reopening, elapsed >= .seconds(6) {
              // 重开时解封装可能需要另一片，始终回到上一次真实出画的位置。
              try await waitOutsidePlayer(at: wait.offset, anchor: reopening.anchor, settings: reopening.settings)
            } else if !paused, relocation == nil, wait.reason == .pending, wait.offset > 0,
              budget.remainingMS > 0, elapsed >= .seconds(1), gapAttempts[wait.offset] != .finished,
              audioChoice != .waitingForTracks {
              // 尚未出画（含暂停重开后直接撞上缺口）时，按已确认锚点核实跳过。
              try await consider(wait, bufferedMS: openingAnchor, openingAnchor: openingAnchor)
            } else if !paused, reopening == nil, relocation == nil, elapsed > .seconds(12) {
              if wait.reason == .pending {
                try await waitOutsidePlayer(at: wait.offset, anchor: 0, settings: player.restartSettings)
              } else if wait.reason == .network {
                state = .failed
                return
              }
            }
          }
          continue
        }
        if player.duration.isFinite, player.duration > 0 { duration = player.duration }
        if state == .opening {
          // 首帧前从零算超出额度的缺口，实际播到时可能已经能安全跳过。
          if reopening == nil { gapAttempts.removeAll() }
          reopening = nil
          state = .playing
        }
        guard !player.isSeeking else { lastPicture = nil; continue }
        guard let clock = player.trialProgressClock else { continue }
        let picture = Int64((clock.picture * 1000).rounded(.down))
        if !paused { quality.picture(clock.picture) }
        if let pausedSince {
          // 暂停不会取消 AVPlayer 的回环分段请求。缺口处及时退役旧载入，保留暂停和音轨选择。
          if player.trialVideoRoute == .loopback, let wait = player.trialWait,
            player.trialRead == nil || wait.reason == .network, picture > 0,
            Self.shouldReleasePausedLoopback(wait, pausedSince: pausedSince, bufferedSeconds: clock.buffered - clock.picture) {
            try await waitOutsidePlayer(at: wait.offset, anchor: picture, settings: player.restartSettings,
              pausedBuffer: clock.buffered - clock.picture)
          }
          continue
        }
        if let previous = lastPicture, picture > previous {
          if picture - previous < 1000, player.trialClock != nil { budget.advance(by: picture - previous) }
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
        if relocation == nil, wait.reason == .pending, player.trialClock != nil,
          budget.remainingMS > 0, gapAttempts[wait.offset] != .finished {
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

  private func consider(_ wait: ProtectedVideoReader.TrialWait, bufferedMS: Int64,
    openingAnchor: Int64? = nil) async throws {
    let beforeFirstFrame = openingAnchor != nil
    let allowsAnyAudio = openingAnchor == 0
    let generation = player.generation
    let reopenAudio = beforeFirstFrame ? reopening?.settings.audioTrackID : nil
    let audio: Int?
    switch Self.gapAudio(
      openingAnchor: openingAnchor,
      reopenAudio: reopenAudio,
      didConfirmInitialTracks: player.didConfirmInitialTracks,
      hasAudioTracks: !player.audioTracks.isEmpty,
      selectedAudioTrackID: player.selectedAudioTrackID
    ) {
    case .ready(let selected):
      audio = selected
    case .waitingForTracks:
      return
    case .unavailable:
      gapAttempts[wait.offset] = .finished
      return
    }
    let usedReopenAudio = beforeFirstFrame && !player.didConfirmInitialTracks && audio != nil
    func sameAudio() -> Bool {
      if allowsAnyAudio && audio == nil { return true }
      if usedReopenAudio && !player.didConfirmInitialTracks { return true }
      return player.selectedAudioTrackID == audio
    }
    func stillWaiting() -> Bool {
      !stopped && !paused && player.generation == generation && player.trialWait == wait && sameAudio()
        && (beforeFirstFrame ? !player.hasFirstFrame : !player.isSeeking) && relocation == nil && player.trialRead == nil
    }
    let sent = stream.ticket
    if gapAttempts[wait.offset] == .retryWithNewTicket { gapAttempts[wait.offset] = .finished }
    let target: Int64?
    do {
      target = try await stream.candidate(offset: wait.offset, bufferedMS: bufferedMS,
        audio: audio, limitMS: budget.remainingMS)
    } catch let error as URLError where error.code == .userAuthenticationRequired && gapAttempts[wait.offset] == nil {
      try Task.checkCancellation()
      guard stillWaiting() else { return }
      // 续期可能比回环断供的保护时间长。让播放循环继续计时，换票成功后才允许再查一次。
      gapAttempts[wait.offset] = .finished
      gapRenewal?.cancel()
      gapRenewal = Task { [weak self] in
        guard let self, (try? await replaceTicket(sent)) == true, stillWaiting() else { return }
        gapAttempts[wait.offset] = .retryWithNewTicket
      }
      return
    } catch {
      target = nil
    }
    try Task.checkCancellation()
    guard stillWaiting() else { return }
    guard let target else {
      gapAttempts[wait.offset] = .finished
      return
    }
    let anchor: Int64
    if let openingAnchor {
      anchor = openingAnchor
    } else {
      guard let clock = player.trialClock, let picture = lastPicture,
        Int64((clock.picture * 1000).rounded(.down)) == picture else { return }
      anchor = picture
    }
    gapAttempts[wait.offset] = .finished
    guard budget.allows(from: anchor, to: target) else { return }
    let settings = (beforeFirstFrame && !player.didConfirmInitialTracks ? reopening?.settings : nil)
      ?? player.restartSettings
    attempts += 1
    heldForGap = false
    state = .verifying
    onPresentationChange?()
    player.setTrialMuted(true)
    player.load(stream.payload, startTime: Double(target) / 1000, selection: selection, restarting: settings)
    let started = ContinuousClock.now
    var firstLanded: Int64?
    while started.duration(to: .now) < .seconds(8) {
      try await Task.sleep(for: .milliseconds(50))
      guard !stopped else { return }
      if paused {
        // 暂停打断的验证没有结论。恢复后先从原位置重开，停到缺口时再验证一次。
        gapAttempts[wait.offset] = nil
        try await waitOutsidePlayer(at: wait.offset, anchor: anchor, settings: settings, reopensFirst: true)
        return
      }
      if player.status == .failed || player.status == .ended || player.trialWait?.offset == wait.offset { break }
      guard player.isPlaybackReady, !player.isSeeking, player.didConfirmInitialTracks,
        sameAudio(), let clock = player.trialClock else { continue }
      let landed = Int64((clock.picture * 1000).rounded(.up))
      guard landed >= target else { continue }
      // 首个真实落点决定少看了多久。确认之后又有新画面才解除静音，不能把静帧算作恢复。
      guard let firstLanded else {
        guard budget.allows(from: anchor, to: landed) else { break }
        firstLanded = landed
        continue
      }
      guard landed > firstLanded else { continue }
      guard landed - firstLanded <= 500, budget.commit(from: anchor, to: firstLanded) else { break }
      reopening = nil
      lastPicture = landed
      lastAdvance = .now
      state = .playing
      player.setTrialMuted(false)
      return
    }
    try await waitOutsidePlayer(at: wait.offset, anchor: anchor, settings: settings)
  }

  /// 缺口查询和单字节探测可能用到刚轮换的旧票。仅当前票受拒时加入主读取的续期。
  private func replaceTicket(_ sent: String) async throws -> Bool {
    try Task.checkCancellation()
    guard !stopped, player.trialRead == nil else { return false }
    if stream.ticket == sent { await player.trialRenewal?(["X-Trial-Ticket": sent]) }
    try Task.checkCancellation()
    return !stopped && player.trialRead == nil && stream.ticket != sent
  }

  func probeDelay(at offset: Int64, minimum: Int64 = 1) async throws -> TimeInterval? {
    let observe: @MainActor @Sendable (ProtectedVideoReader.TrialWait.Reason) -> Void = { [weak self] reason in
      self?.probeWait = .init(reason: reason, offset: offset)
    }
    var challenged = false
    do {
      return try await TrialStream.retry { timeout in
        guard !stopped, !paused, player.trialRead == nil else { return nil }
        if let expiry = player.trialTransferExpiry, expiry <= Date() {
          observe(.gone)
          return 1
        }
        let sent = stream.ticket
        do {
          return try await stream.retryDelay(at: offset, minimum: minimum, timeout: timeout, onWait: observe)
        } catch let error as URLError where error.code == .userAuthenticationRequired && !challenged {
          let replaced = try await replaceTicket(sent)
          guard !stopped, player.trialRead == nil else { return nil }
          if !replaced, renewalRetry != nil {
            observe(.gone)
            return 1
          }
          guard replaced else { throw error }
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
      prebufferSeconds = min(Self.maximumPrebufferSeconds, prebufferSeconds + 2)
    } else {
      prebufferSeconds = 3
    }
    lastResumeMS = anchor
    let bytes = duration > 0 ? Double(stream.size) / duration * Double(prebufferSeconds) : Double(1 << 20)
    return min(stream.size - offset, max(1, Int64(min(bytes.rounded(.up), Double(32 << 20)))))
  }

  private func waitOutsidePlayer(at offset: Int64, anchor: Int64, settings: AetherPlayer.RestartSettings,
    pausedBuffer: Double = 0, reopensFirst: Bool = false) async throws {
    heldForGap = false
    probeWait = player.trialWait
    // 长暂停释放回环载入时，预读缺口可能远在播放点之后。已有足够连续画面就先从暂停点重开，
    // 仍由读取器逐块校验。重开时真正缺数据才探测实际缺口。
    let skipsProbe = reopensFirst
      || (probeWait?.reason == .pending && pausedBuffer >= Double(Self.maximumPrebufferSeconds))
    let minimum = skipsProbe ? 1 : prebuffer(at: offset, anchor: anchor)
    player.stop(keepsDisplayMode: true)
    state = .waiting
    onPresentationChange?()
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
      } else if !skipsProbe || relocation != nil,
        let delay = try await probeDelay(at: offset, minimum: minimum), player.trialRead == nil {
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

/// 局部测量实际出画中断，包含退出引擎等待、验证跳过和重开。用户暂停期间停止计时。
/// 不记录集名、路径或播放位置，不上传，不写入媒体库。
nonisolated struct TrialPlaybackQuality {
  private var last: ContinuousClock.Instant?
  private var position: Double = 0
  private var paused = false
  private var waitBeforePause = Duration.zero
  private(set) var longest = Duration.zero
  private(set) var total = Duration.zero

  mutating func picture(_ seconds: Double, now: ContinuousClock.Instant = .now) {
    guard !paused, seconds > position else { return }
    record(until: now)
    last = now
    position = seconds
  }

  mutating func pause(_ value: Bool, now: ContinuousClock.Instant = .now) {
    guard value != paused else { return }
    // 新画面出现前仍是同一次等待，只扣除用户主动暂停的时间。
    if value, let last { waitBeforePause += last.duration(to: now) }
    paused = value
    last = !value && position > 0 ? now : nil
  }

  private mutating func record(until now: ContinuousClock.Instant) {
    let delay = waitBeforePause + (last?.duration(to: now) ?? .zero)
    waitBeforePause = .zero
    // 忽略正常出画和采样间隔。
    guard delay >= .seconds(1) else { return }
    total += delay
    longest = max(longest, delay)
  }

  var withinBudget: Bool { longest <= .seconds(10) && total <= .seconds(30) }

  @MainActor mutating func finish(ended: Bool, failed: Bool, duration: Double, budget: TrialSkipBudget) {
    record(until: .now)
    let result: String
    if failed { result = "失败" }
    else if !withinBudget { result = "卡顿超限" }
    else if !ended { result = "提前退出" }
    else if duration <= 0 || position < duration - 2 { result = "未确认播完" }
    else { result = "播完" }
    Logger.info("[试看质量] \(result) 最长等待=\(longest) 累计等待=\(total) 跳过=\(budget.count)次/\(budget.totalMS)ms")
  }
}

import Foundation

/// 卡顿的次数和时长。只算时间，不管是不是网速问题。
/// 界限参照 SmartTube：间隔不到一分钟的卡顿连着算次数，一分钟内累计卡满 20 秒也算。
nonisolated struct PlaybackStallHistory {
  static let maximumGap: Duration = .seconds(60)
  static let countLimit = 3
  static let window: Duration = .seconds(60)
  static let durationLimit: Duration = .seconds(20)

  private var count = 0
  private var lastEnd: ContinuousClock.Instant?
  private var current: ContinuousClock.Instant?
  private var windowStart: ContinuousClock.Instant?
  private var stalled: Duration = .zero

  /// 开始一次卡顿，返回再卡多久就该提示；次数已经够了时为零。
  mutating func begin(at now: ContinuousClock.Instant, continuing: Bool = false) -> Duration {
    let isConsecutive = lastEnd.map { $0.duration(to: now) < Self.maximumGap } ?? false
    if !isConsecutive { count = 1 }
    else if !continuing { count += 1 }
    if windowStart.map({ $0.duration(to: now) > Self.window }) ?? true {
      windowStart = now
      stalled = .zero
    }
    current = now
    return count >= Self.countLimit ? .zero : max(.zero, Self.durationLimit - stalled)
  }

  mutating func end(at now: ContinuousClock.Instant) {
    guard let start = current else { return }
    current = nil
    lastEnd = now
    stalled += start.duration(to: now)
  }

  /// 后来发现是断线，这一次不算。
  mutating func discard() {
    guard current != nil else { return }
    current = nil
    count -= 1
  }
}

/// 网速跟不上、反复卡顿时提示一次，每个文件最多一次。
@MainActor
final class SlowSourceMonitor {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum Playback {
    case running
    /// 正常播放中停下来缓冲。
    case stalled
    /// 停下来时片源正在重连，由断流提示说明。
    case disconnected
    /// 起播、跳转、重新载入、换集或暂停。
    case interrupted
  }

  /// 起播、跳转后画面走满这么久才算播起来，之前的等待不算卡顿。
  static let settledSeconds = 0.5

  private enum Progress {
    case waiting
    /// 刚从缺数据的卡顿中恢复，画面还没走稳。再卡住时只累计时长。
    case recovering
    case settled
  }

  private let isShortOfData: () -> Bool
  private let notify: () -> Void
  private var history = PlaybackStallHistory()
  private var playedFrom: Double?
  private var progress = Progress.waiting
  private var didNotify = false
  private var pendingNotice: Task<Void, Never>?

  init(isShortOfData: @escaping () -> Bool, notify: @escaping () -> Void) {
    self.isShortOfData = isShortOfData
    self.notify = notify
  }

  /// 换了文件，重新数。
  func reset() {
    update(.interrupted)
    history = PlaybackStallHistory()
    didNotify = false
  }

  /// 画面走到了这里（秒）。
  func playbackAdvanced(to position: Double) {
    guard progress != .settled else { return }
    guard let playedFrom, position >= playedFrom else {
      playedFrom = position
      return
    }
    if position - playedFrom >= Self.settledSeconds { progress = .settled }
  }

  func update(_ playback: Playback, at now: ContinuousClock.Instant = .now) {
    switch playback {
    case .running:
      if pendingNotice != nil { progress = .recovering }
      endStall(at: now)
    case .stalled:
      guard progress != .waiting else { return }
      let continuing = progress == .recovering
      waitUntilSettled()
      // 数据到了却放不动是解码跟不上，与 mpv 一样不算缓冲不足。
      guard !didNotify, isShortOfData() else { return }
      scheduleNotice(after: history.begin(at: now, continuing: continuing))
    case .disconnected:
      history.discard()
      endStall(at: now)
      waitUntilSettled()
    case .interrupted:
      endStall(at: now)
      waitUntilSettled()
    }
  }

  private func scheduleNotice(after remaining: Duration) {
    guard remaining > .zero else { return present() }
    pendingNotice = Task { [weak self] in
      try? await Task.sleep(for: remaining)
      guard !Task.isCancelled, let self, self.isShortOfData() else { return }
      self.present()
    }
  }

  private func endStall(at now: ContinuousClock.Instant) {
    pendingNotice?.cancel()
    pendingNotice = nil
    history.end(at: now)
  }

  private func waitUntilSettled() {
    progress = .waiting
    playedFrom = nil
  }

  private func present() {
    didNotify = true
    notify()
  }
}

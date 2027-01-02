import Foundation
import UIKit

extension PreparedPlayback {
  var progressKey: PlaybackProgressKey {
    PlaybackProgressKey(item, on: connection, versionItemID: versionSource.itemID)
  }

  /// 剧集与播放器共用片尾起点。电影仍只认服务器的原生片尾标记。
  fileprivate func creditsStartForProgress(duration: Double?) -> Double? {
    guard item.kind == .episode else { return stream.source.creditsStartSeconds }
    guard let duration, isFinalFile, !isExtraVersion else { return nil }
    return segments(for: duration).first { $0.kind == .credits }?.start
  }
}

/// 向媒体服务器发送播放状态上报和观看进度写回的队列。由协调器持有，所有播放会话共用，按排队顺序逐条发送：
/// 同一次播放的开始、进度、停止、写回不会乱序（后发的停止先到，服务器后台就一直显示“正在播放”），
/// 上一次播放的写回也不会晚于下一次播放的写回，把较新的续播点盖回旧值。
/// 每个请求最多等 15 秒（`MediaServerHTTP.sharedSession`），所以不能让积压无限增长：还没发出的进度只留同一条目最新的一条，
/// 排进停止或保存进度时，同一条目还没发出的进度（和更早的保存进度）直接丢弃，停止上报不必排在一串过期进度后面。
/// 队列属于建立它的会话（`PlaybackScope`）：会话拆除后不再发送，已排队和之后排入的都不发。
@MainActor
final class PlaybackReporter {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum Kind {
    case start
    case progress
    /// 初次确认和手动切轨各自携带当时的轨道，不能与周期进度合并。
    case tracks
    /// 绑定复核后只更新本机续播点。一个电影可能对应多张盘，不能按条目把这些写入合并。
    case localPosition
    /// 只写回观看进度，播放继续。
    case saveProgress
    /// 停止上报和观看进度写回。
    case finish
  }

  /// 上报针对的条目：同一台服务器、同一个服务器用户的同一个条目。
  nonisolated struct Item: Hashable, Sendable {
    let identity: PlaybackReportingIdentity
    let itemID: String

    @MainActor static func file(_ id: String, on connection: any MediaServerConnection) -> Self {
      Self(identity: connection.reportingIdentity, itemID: id)
    }
  }

  private struct Job {
    let sequence: Int
    let kind: Kind
    let item: Item
    /// 手动标记使用目录目标。直连进度仍按地址和用户共享，不改变合并队列的键。
    let destination: PlaybackServer.Destination?
    let update: Update?
    let canSend: @MainActor () -> Bool
    let work: @MainActor () async -> Void

    @MainActor var pendingUpdate: Update? { canSend() ? update : nil }
    @MainActor var hasPendingProgress: Bool { kind == .localPosition || pendingUpdate != nil }
  }

  private struct Waiter {
    let id: UUID
    let sequence: Int
    let continuation: CheckedContinuation<Void, Never>
  }

  private var pending: [Job] = []
  private var running: Job?

  struct Update {
    let target: PlaybackProgressKey
    let progress: WatchProgress
    let measurement: PlaybackPart.Measurement?

    /// 进度按写入目标共享，片长另由分段按实际片源核对。没有明确分卷归属时不复用片长。
    @discardableResult
    func apply(to item: inout ServerMediaItem, for key: PlaybackProgressKey) -> PlaybackPart.Measurement? {
      guard target.sharesProgress(with: key, fileID: progress.itemID) else { return nil }
      let matched = target == key && key.versionItemID != nil ? measurement : nil
      item.record(progress, measurement: matched)
      return matched
    }
  }

  var hasPendingFinish: Bool {
    running?.kind == .finish || pending.contains { $0.kind == .finish }
  }

  func canRetryFinish(for item: Item) -> Bool {
    scope.canContinue && !pending.contains { $0.item == item && $0.kind != .localPosition }
  }

  var hasPendingProgress: Bool {
    running?.hasPendingProgress == true || pending.contains { $0.hasPendingProgress }
  }

  /// 播放器关闭后，停止上报仍可能在排队或等服务器确认。
  func hasReports(for destination: PlaybackServer.Destination) -> Bool {
    running?.destination == destination || pending.contains { $0.destination == destination }
  }

  var progressRead: PlaybackProgressRead {
    var read = PlaybackProgressRead(scope: scope)
    if let update = running?.pendingUpdate { read.include(update) }
    for job in pending {
      if let update = job.pendingUpdate { read.include(update) }
    }
    return read
  }

  private var nextSequence = 0
  private var drainTask: Task<Void, Never>?
  private var waiters: [Waiter] = []
  /// 所属播放会话的作用域：拆除后队列整体作废，不再借任何凭据发请求。
  let scope: PlaybackScope

  init(scope: PlaybackScope) {
    self.scope = scope
  }

  func enqueue(
    _ kind: Kind, for item: Item, destination: PlaybackServer.Destination? = nil,
    update: Update? = nil, reports: PlaybackReporting? = nil,
    _ work: @escaping @MainActor () async -> Void
  ) {
    let canSend = reports?.sendCheck() ?? { @MainActor @Sendable in true }
    guard scope.canContinue, canSend() else { return }
    let superseded: Set<Kind>
    switch kind {
    case .start, .tracks, .localPosition: superseded = []
    case .progress: superseded = [.progress]
    case .saveProgress, .finish: superseded = [.progress, .saveProgress]
    }
    if !superseded.isEmpty {
      pending.removeAll { $0.item == item && superseded.contains($0.kind) }
    }
    pending.append(Job(sequence: nextSequence, kind: kind, item: item, destination: destination ?? item.identity.destination,
      update: update, canSend: canSend, work: work))
    nextSequence += 1
    resumeFinishedWaiters()
    if drainTask == nil {
      drainTask = Task { await self.drain() }
    }
  }

  /// 等此刻已排进队的上报和写回发完（或被同一条目更新的一条取代）。任务取消时立即返回。
  func waitForQueued() async {
    await wait(through: nextSequence - 1)
  }

  /// 同 `waitForQueued()`，但最多等 `limit`。
  func waitForQueued(atMost limit: Duration) async {
    let sequence = nextSequence - 1
    guard !isFinished(through: sequence) else { return }
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await self.wait(through: sequence) }
      group.addTask { try? await Task.sleep(for: limit) }
      await group.next()
      group.cancelAll()
    }
  }

  private func drain() async {
    while !pending.isEmpty {
      guard scope.canContinue else {
        pending.removeAll()
        resumeFinishedWaiters()
        break
      }
      let job = pending.removeFirst()
      if job.canSend() {
        running = job
        await job.work()
        if scope.canContinue, job.kind != .localPosition { scope.items.didReport(job.item, update: job.update) }
      }
      running = nil
      resumeFinishedWaiters()
    }
    drainTask = nil
  }

  /// 会话拆除：丢弃还没发出去的上报，等待者立即结束。已经发出的请求由各自的会话校验负责。
  func tearDown() {
    pending.removeAll()
    drainTask?.cancel()
    drainTask = nil
    running = nil
    resumeFinishedWaiters()
  }

  /// 队列先进先出：序号不大于 `sequence` 的都已发完或被丢弃，等价于正在发送的和排在最前的都比它新。
  private func isFinished(through sequence: Int) -> Bool {
    if let running, running.sequence <= sequence { return false }
    guard let first = pending.first else { return true }
    return first.sequence > sequence
  }

  private func wait(through sequence: Int) async {
    guard !isFinished(through: sequence) else { return }
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled || isFinished(through: sequence) {
          continuation.resume()
        } else {
          waiters.append(Waiter(id: id, sequence: sequence, continuation: continuation))
        }
      }
    } onCancel: {
      Task { @MainActor in self.resumeWaiter(id) }
    }
  }

  private func resumeFinishedWaiters() {
    let finished = waiters.filter { isFinished(through: $0.sequence) }
    guard !finished.isEmpty else { return }
    waiters.removeAll { isFinished(through: $0.sequence) }
    finished.forEach { $0.continuation.resume() }
  }

  private func resumeWaiter(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume()
  }
}

extension PlaybackReporter.Update {
  /// 条目和片源均取自正在播放的文件。是否允许发往服务器由写回入口检查。
  init(
    for playback: PreparedPlayback, position: Double, viewingStart: Double, playerSeconds: Double?, stopping: Bool = false
  ) {
    let duration = playback.durationSeconds(playerSeconds: playerSeconds)
    let completed: Bool
    switch playback.resumePolicy {
    case .moviePilotLocal:
      // MP 只在停止时按 95% 判定完播。普通退出保留实际位置，片尾切集由下一集确认后结算。
      completed = stopping && duration.map { $0 > 0 && position >= $0 * 0.95 } == true
    case .standard:
      let completion = PlaybackResumePolicy.completionSeconds(
        durationSeconds: duration, creditsStartSeconds: playback.creditsStartForProgress(duration: duration))
      // 从片尾续播时仍按通常的 90% 判断，避免刚打开就清掉续播点。
      let reachedCredits = completion.map { viewingStart < $0 && position >= $0 } ?? false
      completed = reachedCredits || PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration)
    }
    let progress = WatchProgress(
      itemID: playback.stream.item.id, completed: completed,
      positionSeconds: position, durationSeconds: duration, playedAt: Date())
    self.init(target: playback.progressKey, progress: progress, measurement: playback.measurement(playerSeconds: playerSeconds))
  }

  /// Local 按停止位置判定完播。跳过片尾等同于播到末尾，沿用受播放会话保护的同一次停止上报。
  func completingCredits(for playback: PreparedPlayback) -> Self? {
    guard playback.resumePolicy == .moviePilotLocal, playback.item.kind == .episode, !playback.isTemporary,
      !progress.completed, let duration = progress.durationSeconds, duration.isFinite, duration > 0,
      let credits = playback.creditsStartForProgress(duration: duration), progress.positionSeconds >= credits
    else { return nil }
    let completed = WatchProgress(itemID: progress.itemID, completed: true, positionSeconds: duration,
      durationSeconds: duration, playedAt: progress.playedAt)
    return Self(target: target, progress: completed, measurement: measurement)
  }
}

/// 申请一段后台执行时间，`work` 完成或系统收回时结束。
enum BackgroundExecution {
  private final class Assertion {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
      guard id != .invalid else { return }
      UIApplication.shared.endBackgroundTask(id)
      id = .invalid
    }
  }

  static func run(named name: String, _ work: @escaping @MainActor () async -> Void) {
    let assertion = Assertion()
    assertion.id = UIApplication.shared.beginBackgroundTask(withName: name) { assertion.end() }
    Task {
      await work()
      assertion.end()
    }
  }
}

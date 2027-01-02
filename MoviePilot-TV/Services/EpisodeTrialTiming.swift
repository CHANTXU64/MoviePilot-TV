import Combine
import UIKit

/// 只测本次前台主动发起的试看。阶段取 TV 首次观察时间，不能据此推断下载器的精确完成时间。
@MainActor
final class EpisodeTrialTiming {
  nonisolated deinit {}
  enum Step: String {
    case start, authorized, libraryLookup, historyLookup, duplicateCheck
    case created, rulesReady, searchSubmitted, newReceipt, existingReceipt
    case downloading, resource, awaitingOrganization, organizing, transferred, scanRequested
    case streamOffered, streamSelected, streamFirstFrame
    case ready, stopped, interrupted
  }

  struct Sample {
    let id: UUID
    let step: Step
    let elapsed: Duration
  }

  private struct Trace {
    let id = UUID()
    let began = ContinuousClock.now
    var seen = Set<Step>()
    enum Phase { case queued, running, following }
    var phase = Phase.queued
  }

  private var active = [String: Trace]()
  private var lifecycle: AnyCancellable?
  var report: (Sample) -> Void = { sample in
    Logger.info("[试看计时] \(sample.id) \(sample.step.rawValue) +\(sample.elapsed)")
  }

  init() {
    lifecycle = NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
      .sink { [weak self] _ in
        MainActor.assumeIsolated { self?.interrupt() }
      }
  }

  /// 同一集的并发点击共用在途提交，第二次点击不重置计时，也不提前结束第一次的记录。
  func measureStart(
    _ key: String, _ work: () async -> EpisodeTrialProgress
  ) async -> EpisodeTrialProgress {
    if let current = active[key] {
      guard current.phase == .following else { return await work() }
      finish(key, .interrupted)
    }
    if active.count >= 32, let oldest = active.min(by: { $0.value.began < $1.value.began }) {
      finish(oldest.key, .interrupted)
    }
    let trace = Trace()
    active[key] = trace
    mark(key, .start)
    let result = await work()
    if active[key]?.id == trace.id {
      active[key]?.phase = .following
      observe(key, result)
    }
    return result
  }

  /// 用户点击后先等同季在途操作结束。只有新发起的操作开始执行后，查询和进度才属于这次计时。
  func startWork(_ key: String) {
    active[key]?.phase = .running
  }

  func mark(_ key: String, _ step: Step) {
    switch step {
    case .start, .authorized, .interrupted, .stopped: break
    default: guard active[key]?.phase != .queued else { return }
    }
    guard active[key]?.seen.insert(step).inserted == true, let trace = active[key] else { return }
    report(Sample(id: trace.id, step: step, elapsed: trace.began.duration(to: .now)))
  }

  private func finish(_ key: String, _ step: Step) {
    mark(key, step)
    active[key] = nil
  }

  func interrupt() {
    for key in active.keys { finish(key, .interrupted) }
  }

  func observe(_ key: String, _ progress: EpisodeTrialProgress) {
    guard let trace = active[key], trace.phase != .queued else { return }
    switch progress {
    case .downloading: mark(key, .downloading)
    case .downloadingResource: mark(key, .resource)
    case .waitingForOrganization: mark(key, .awaitingOrganization)
    case .organizing: mark(key, .organizing)
    case .waitingForLibrary: mark(key, .transferred)
    case .ready: finish(key, .ready)
    case .searching, .cancelling, .submissionUnconfirmed: break
    default: finish(key, .stopped)
    }
  }
}

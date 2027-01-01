import Combine
import UIKit

/// 只测本次前台主动发起的试看。阶段取 TV 首次观察时间，不能据此推断下载器的精确完成时间。
@MainActor
final class EpisodeTrialTiming {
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

  func begin(_ key: String) {
    if active[key] != nil { finish(key, .interrupted) }
    if active.count >= 32, let oldest = active.min(by: { $0.value.began < $1.value.began }) {
      finish(oldest.key, .interrupted)
    }
    active[key] = Trace()
    mark(key, .start)
  }

  func mark(_ key: String, _ step: Step) {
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

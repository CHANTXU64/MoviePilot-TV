import Foundation

/// 录像看到哪里。Dispatcharr 没有地方按人记，所以按 MoviePilot 账号存在本机。
@MainActor
struct DispatcharrWatchPositions {
  nonisolated struct Position: Codable, Sendable {
    let seconds: Double
    let duration: Double?

    var fraction: Double? { PlaybackResumePolicy.progressFraction(positionSeconds: seconds, durationSeconds: duration) }
  }

  let account: AccountDataScope
  /// 服务器地址。录像编号只在同一台服务器上有意义。
  let server: String

  private var saved: [String: [String: Position]] {
    account.decoded([String: [String: Position]].self, for: .liveTVRecordingPositions) ?? [:]
  }

  /// 按录像编号。只有能接着看的，刚开头和看完的不留。
  var all: [String: Position] { saved[server] ?? [:] }

  func record(_ progress: WatchProgress) {
    let seconds = progress.completed ? nil : PlaybackResumePolicy.resumePosition(
      positionSeconds: progress.positionSeconds, durationSeconds: progress.durationSeconds)
    var positions = all
    positions[progress.itemID] = seconds.map { Position(seconds: $0, duration: progress.durationSeconds) }
    save(positions, policy: .userIntent)
  }

  /// 服务器上已经没有的录像不再留着位置。
  func removeAll(except ids: Set<String>) {
    let positions = all
    let kept = positions.filter { ids.contains($0.key) }
    if kept.count < positions.count { save(kept, policy: .maintenance) }
  }

  private func save(_ positions: [String: Position], policy: AccountPreferenceWritePolicy) {
    var saved = saved
    saved[server] = positions.isEmpty ? nil : positions
    account.save(saved, for: .liveTVRecordingPositions, policy: policy)
  }
}

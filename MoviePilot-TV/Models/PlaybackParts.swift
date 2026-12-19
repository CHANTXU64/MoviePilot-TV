import Foundation

/// 列表里的段只需要条目身份和观看记录。媒体源、播放会话和轨道在切到该段时现取。
nonisolated struct PlaybackPart: Identifiable, Equatable, Sendable {
  let id: String
  var runtimeSeconds: Double?
  var position: Double
  var played: Bool
  var lastPlayedAt: Date?

  init(_ item: ServerMediaItem, id: String? = nil) {
    self.id = id ?? item.id
    runtimeSeconds = item.runtimeSeconds
    position = item.resumePositionSeconds
    played = item.played
    lastPlayedAt = item.lastPlayedAt
  }

  var resumePosition: Double? {
    PlaybackResumePolicy.resumePosition(positionSeconds: position, durationSeconds: runtimeSeconds)
  }

  /// 重看时服务器会保留 Played，仍可从这次的有效位置继续。
  var completed: Bool {
    (played && resumePosition == nil)
      || PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: runtimeSeconds)
  }

  mutating func record(_ progress: WatchProgress) {
    position = progress.completed ? 0 : progress.positionSeconds
    played = progress.completed || played
    lastPlayedAt = progress.playedAt
    runtimeSeconds = progress.durationSeconds ?? runtimeSeconds
  }

  /// AdditionalParts 返回的 Video 可以单独取流，但不作为电影或单集参与匹配。
  var streamItem: ServerMediaItem {
    ServerMediaItem(
      id: id, kind: .other, runtimeSeconds: runtimeSeconds, resumePositionSeconds: position,
      played: played, lastPlayedAt: lastPlayedAt)
  }
}

/// 详情与选集用整部的观看状态，起播只使用目标段自己保存的位置。
nonisolated struct PlaybackWatchState: Equatable, Sendable {
  let completed: Bool
  let resumes: Bool
  let fraction: Double?
  let duration: Double?
  let watchedSeconds: Double
  let lastPlayedAt: Date?

  init(_ item: ServerMediaItem) {
    let parts = item.parts
    guard !parts.isEmpty else {
      let position = item.resumePositionSeconds
      duration = item.runtimeSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
      watchedSeconds = position
      lastPlayedAt = item.lastPlayedAt
      completed = item.played || PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration)
      fraction = PlaybackResumePolicy.progressFraction(positionSeconds: position, durationSeconds: duration)
      resumes = item.kind == .movie ? fraction != nil
        : PlaybackResumePolicy.resumePosition(positionSeconds: position, durationSeconds: duration) != nil
      return
    }

    let target = parts.first { !$0.completed }
    completed = target == nil
    resumes = !completed && parts.contains { $0.completed || $0.position > 0 }
    lastPlayedAt = parts.compactMap(\.lastPlayedAt).max()
    let total = parts.reduce(0) { $0 + ($1.runtimeSeconds ?? 0) }
    duration = total.isFinite && parts.allSatisfy { ($0.runtimeSeconds ?? 0) > 0 } ? total : nil
    watchedSeconds = parts.filter(\.completed).reduce(max(0, target?.position ?? 0)) { $0 + ($1.runtimeSeconds ?? 0) }
    if resumes, let duration, watchedSeconds > 0 {
      fraction = min(1, watchedSeconds / duration)
    } else {
      fraction = nil
    }
  }
}

nonisolated extension ServerMediaItem {
  var watchState: PlaybackWatchState { PlaybackWatchState(self) }
  var hasMultipleParts: Bool { (partCount ?? 0) > 1 && hasFile && (kind == .movie || kind == .episode) }
}
